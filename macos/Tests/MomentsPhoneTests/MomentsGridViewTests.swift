import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// The iPhone Moments grid (maple 2026-12-13): the tier it keeps, the
/// pinch anywhere on it (on a photo too) that crossfades two tiers and
/// settles with the photo under the fingers, the 9 → 5 tap, and loading
/// only the screenful. Synthetic in-memory data only.
@MainActor
final class MomentsGridViewTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults?
    private var folders: [URL] = []
    private var windows: [UIWindow] = []
    /// Every test's store, kept for the whole run: a tile's picture can
    /// still be loading when its test ends, and must not find its store gone.
    private static var containers: [ModelContainer] = []

    override func setUp() async throws {
        suiteName = "MomentsGridViewTests.\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() async throws {
        defaults = nil
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows.removeAll()
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders.removeAll()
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

    /// The pinch sits on the grid itself, so it starts on a photo as well
    /// as between them (maple 2026-12-13: on a photo it did nothing); once
    /// it is a pinch the photo under it is not tapped, and it may run only
    /// with the grid's scrolling and the sideways-swipe guard, never with
    /// the long-press menu, a tap or another pan.
    func testThePinchIsOnTheGridCancelsTheTapUnderItAndRunsOnlyWithScrolling() throws {
        let controller = MomentsGridController()
        controller.loadViewIfNeeded()
        let collectionView: UICollectionView = controller.collectionView
        let pinches: [UIGestureRecognizer] = (collectionView.gestureRecognizers ?? []).filter { $0.name == "moments.gridPinch" }
        XCTAssertEqual(pinches.count, 1)
        let pinch = try XCTUnwrap(pinches.first as? UIPinchGestureRecognizer)
        let driver = try XCTUnwrap(pinch.delegate as? MomentsGridPinchDriver)
        XCTAssertTrue(driver === controller.pinch)
        XCTAssertTrue(pinch.cancelsTouchesInView, "a pinch must cancel the tap on the photo under it")
        XCTAssertFalse(pinch.delaysTouchesBegan, "a tap must not wait for the pinch")
        XCTAssertFalse(driver.gestureRecognizerShouldBegin(pinch), "no photos and no window: no pinch")

        XCTAssertTrue(driver.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: collectionView.panGestureRecognizer))
        let guardView = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        PhoneSidewaysSwipeGuard.attach(to: guardView)
        let sideways = try XCTUnwrap(guardView.gestureRecognizers?.first { $0.name == "moments.sidewaysSwipeGuard" })
        XCTAssertTrue(driver.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: sideways))

        let menuDriver = UILongPressGestureRecognizer()
        menuDriver.name = "com.apple.UIKit.longPressClickDriverPrimary"
        collectionView.addGestureRecognizer(menuDriver)
        let tap = UITapGestureRecognizer()
        collectionView.addGestureRecognizer(tap)
        let otherPan = UIPanGestureRecognizer()
        collectionView.addGestureRecognizer(otherPan)
        let before: Set<ObjectIdentifier> = Set((collectionView.gestureRecognizers ?? []).map(ObjectIdentifier.init))
        collectionView.addInteraction(UIContextMenuInteraction(delegate: MenuDelegate()))
        let menuRecognizers: [UIGestureRecognizer] = (collectionView.gestureRecognizers ?? []).filter {
            !before.contains(ObjectIdentifier($0))
        }
        for other in [menuDriver, tap, otherPan] + menuRecognizers {
            XCTAssertFalse(
                driver.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: other),
                "the pinch must not run with \(other) on the grid"
            )
        }
        XCTAssertFalse(driver.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: UIPanGestureRecognizer()))
    }

    /// As in Photos: between two tiers both are drawn, the denser one
    /// fading in as the fingers close; on lifting, the grid settles on the
    /// nearest tier with the photo that was under the fingers still there,
    /// and lifting the second finger opens nothing.
    func testAPinchOnAPhotoCrossfadesTwoTiersAndSettlesWithThePhotoUnderTheFingers() throws {
        var changes: [(MomentsGridZoomTier, MomentsGridZoomTier)] = []
        let controller = try makeGrid(sectionSizes: [120, 120, 120], tier: .threeColumns, reduceMotion: false) { next, old in
            changes.append((next, old))
        }
        let collectionView: UICollectionView = controller.collectionView
        // Two fingers around the middle of photo 31 (eleventh row, middle
        // column), a little above the middle of the screen.
        let photoFrame: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 31)
        collectionView.setContentOffset(
            CGPoint(x: 0, y: photoFrame.midY - collectionView.bounds.height * 0.45),
            animated: false
        )
        collectionView.layoutIfNeeded()
        let contentPoint = CGPoint(x: photoFrame.midX, y: photoFrame.midY)
        let fingers = CGPoint(x: contentPoint.x - collectionView.contentOffset.x, y: contentPoint.y - collectionView.contentOffset.y)
        let anchor = try XCTUnwrap(controller.layout.geometry.anchor(at: contentPoint))
        XCTAssertEqual(anchor.section, 0)
        XCTAssertEqual(anchor.item, 31, "the fingers start on a photo")

        let driver: MomentsGridPinchDriver = controller.pinch
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        XCTAssertTrue(driver.isActive)
        XCTAssertFalse(driver.acceptsTaps)
        XCTAssertEqual(driver.canvas.shownLayers.map { $0.tier }, [.threeColumns])

        driver.pinchChanged(scale: 0.8, fingers: fingers)
        let between = driver.canvas.shownLayers
        XCTAssertEqual(between.map { $0.tier }, [.threeColumns, .fiveColumns], "both tiers are drawn, the denser on top")
        let overlay: CGFloat = try XCTUnwrap(between.last?.opacity)
        XCTAssertGreaterThan(overlay, 0)
        XCTAssertLessThan(overlay, 1)
        XCTAssertGreaterThan(between[1].tiles, between[0].tiles, "the denser tier shows more photos")

        // Opening the fingers again takes the denser tier away again.
        driver.pinchChanged(scale: 0.98, fingers: fingers)
        XCTAssertEqual(driver.canvas.shownLayers.map { $0.tier }, [.threeColumns])

        driver.pinchChanged(scale: 0.62, fingers: fingers)
        driver.pinchEnded(velocity: 0)

        let deadline = Date().addingTimeInterval(3)
        while driver.isActive, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(driver.isActive)
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty, "the canvas steps aside once settled")
        XCTAssertEqual(controller.tier, .fiveColumns)
        XCTAssertEqual(controller.layout.geometry.tier, .fiveColumns)
        XCTAssertEqual(changes.map { $0.0 }, [.fiveColumns])
        XCTAssertEqual(changes.map { $0.1 }, [.threeColumns])
        XCTAssertEqual(collectionView.accessibilityValue, "5")
        let settledY: CGFloat = controller.layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
        XCTAssertEqual(settledY, fingers.y, accuracy: 1, "the photo stays under the fingers")
        XCTAssertFalse(
            controller.collectionView(collectionView, shouldSelectItemAt: IndexPath(item: anchor.item, section: anchor.section)),
            "lifting the second finger must not open the photo"
        )
    }

    /// A quick close goes one tier further than where the fingers stopped.
    func testAFlickSettlesOneTierFurther() throws {
        let controller = try makeGrid(sectionSizes: [200], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
        let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
        controller.pinch.pinchBegan(at: contentPoint, fingers: fingers)
        controller.pinch.pinchChanged(scale: 0.92, fingers: fingers)
        controller.pinch.pinchEnded(velocity: -2)
        XCTAssertEqual(controller.tier, .fiveColumns)
    }

    func testNineColumnTapStepsToFiveWhileOtherTiersOpenThePhoto() throws {
        let router = PhoneRouter()
        let controller = try makeGrid(sectionSizes: [60], tier: .nineColumns, router: router)
        let collectionView: UICollectionView = controller.collectionView
        let tapped = IndexPath(item: 22, section: 0)

        XCTAssertTrue(controller.collectionView(collectionView, shouldSelectItemAt: tapped))
        controller.collectionView(collectionView, didSelectItemAt: tapped)
        XCTAssertEqual(controller.tier, .fiveColumns, "a tap in nine columns opens the grid out to five")
        XCTAssertTrue(router.momentsPath.isEmpty)

        // The pure routing every tier follows.
        if case .stepDownToFiveColumns(let anchorID) = MomentsGridZoomTier.nineColumns.tapAction(for: "photo-9") {
            XCTAssertEqual(anchorID, "photo-9")
        } else {
            XCTFail("Expected 9-column tap to step down to 5 columns")
        }
        for tier in [MomentsGridZoomTier.fiveColumns, .threeColumns, .oneColumn] {
            guard case .openPhoto = tier.tapAction(for: "p") else {
                return XCTFail("Expected \(tier.columnCount)-column tap to open the photo")
            }
        }

        // Once the step has settled, a tap opens the photo.
        let later = try makeGrid(sectionSizes: [60], tier: .fiveColumns, router: router)
        later.collectionView(later.collectionView, didSelectItemAt: IndexPath(item: 7, section: 0))
        XCTAssertEqual(router.tab, .moments)
        XCTAssertEqual(router.momentsPath, [.photo("s0-7", memoryID: nil)])
    }

    /// The layout works out only what is on screen, whatever the library's
    /// size, and a tier the page hands over keeps the photo in the middle
    /// of the screen where it was.
    func testOnlyTheScreenfulIsLaidOutAndATierChangeKeepsTheMiddlePhoto() throws {
        let controller = try makeGrid(sectionSizes: Array(repeating: 100, count: 40), tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        collectionView.setContentOffset(CGPoint(x: 0, y: 30_000), animated: false)
        collectionView.layoutIfNeeded()

        let shown: Int = controller.layout.layoutAttributesForElements(in: collectionView.bounds)?.count ?? 0
        XCTAssertGreaterThan(shown, 0)
        XCTAssertLessThan(shown, 60, "3 columns on one screen of 4,000 photos")

        let anchor = try XCTUnwrap(controller.anchorAtViewportMiddle())
        let before: CGFloat = controller.layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
        controller.show(tier: .nineColumns, keeping: anchor)
        XCTAssertEqual(controller.layout.geometry.tier, .nineColumns)
        let after: CGFloat = controller.layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
        XCTAssertEqual(after, before, accuracy: 1)
        let dense: Int = controller.layout.layoutAttributesForElements(in: collectionView.bounds)?.count ?? 0
        XCTAssertLessThan(dense, 260, "9 columns on one screen of 4,000 photos")
    }

    /// Photos about to scroll in are warmed; those that scroll away before
    /// their turn are dropped.
    func testPrefetchingQueuesWhatScrollsInAndDropsWhatScrollsAway() throws {
        let controller = try makeGrid(sectionSizes: [40], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let paths: [IndexPath] = (30..<36).map { IndexPath(item: $0, section: 0) }
        controller.collectionView(collectionView, prefetchItemsAt: paths)
        controller.collectionView(collectionView, prefetchItemsAt: paths)
        for item in 30..<36 {
            XCTAssertEqual(controller.prefetchQueue.filter { $0 == "s0-\(item)" }.count, 1, "each photo is queued once")
        }
        controller.collectionView(collectionView, cancelPrefetchingForItemsAt: [IndexPath(item: 31, section: 0)])
        XCTAssertFalse(controller.prefetchQueue.contains("s0-31"))
        XCTAssertTrue(controller.prefetchQueue.contains("s0-32"))
        // Leaving the page stops warming and drops what was queued.
        controller.viewDidDisappear(false)
        XCTAssertTrue(controller.prefetchQueue.isEmpty)
    }

    /// When the fingers begin closing, the photos the shrinking grid will
    /// bring on screen are warmed at the nine-column size, nearest the
    /// fingers first, so they come with their pictures, not as grey tiles
    /// (as #583 did; review of #585).
    func testAClosingPinchWarmsThePhotosItWillShowNearestFirst() throws {
        let controller = try makeGrid(sectionSizes: [600], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        collectionView.setContentOffset(CGPoint(x: 0, y: 12_000), animated: false)
        collectionView.layoutIfNeeded()
        let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.height * 0.5)
        let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
        let anchor = try XCTUnwrap(controller.layout.geometry.anchor(at: contentPoint))
        let driver: MomentsGridPinchDriver = controller.pinch
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        driver.pinchChanged(scale: 1.05, fingers: fingers)
        XCTAssertTrue(controller.pinchWarmIDs.isEmpty, "opening the fingers brings no new photos")

        driver.pinchChanged(scale: 0.9, fingers: fingers)
        let warmed: [String] = controller.pinchWarmIDs
        let onScreen = Set(collectionView.indexPathsForVisibleItems.map { "s0-\($0.item)" })
        XCTAssertGreaterThan(warmed.count, 100, "nine columns show many more photos than three")
        XCTAssertLessThan(warmed.count, 260)
        XCTAssertTrue(onScreen.isDisjoint(with: warmed), "the photos on screen are loaded already")
        XCTAssertEqual(Set(warmed).count, warmed.count)
        let first: Int = try XCTUnwrap(warmed.first.flatMap { Int($0.dropFirst(3)) })
        XCTAssertLessThanOrEqual(abs(first - anchor.item), 27, "the nearest photos come first")
        let last: Int = try XCTUnwrap(warmed.last.flatMap { Int($0.dropFirst(3)) })
        XCTAssertGreaterThan(abs(last - anchor.item), abs(first - anchor.item))
        driver.pinchEnded(velocity: 0)

        // At nine columns nothing new can come on screen.
        let dense = try makeGrid(sectionSizes: [600], tier: .nineColumns)
        let middle = CGPoint(x: 200, y: 400 + dense.collectionView.contentOffset.y)
        dense.pinch.pinchBegan(at: middle, fingers: CGPoint(x: 200, y: 400))
        dense.pinch.pinchChanged(scale: 0.8, fingers: CGPoint(x: 200, y: 400))
        XCTAssertTrue(dense.pinchWarmIDs.isEmpty)
        dense.pinch.pinchEnded(velocity: 0)
    }

    /// New data arriving mid-pinch (an iCloud sync, a filter) waits until
    /// the pinch settles, so the canvas never shows a photo at another's
    /// place and the anchor stays on its photo; it then applies in the
    /// tier the pinch settled on (review of #585).
    func testWhatArrivesDuringAPinchWaitsForItToSettle() throws {
        let controller = try makeGrid(sectionSizes: [120], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
        let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
        let driver: MomentsGridPinchDriver = controller.pinch
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        driver.pinchChanged(scale: 0.8, fingers: fingers)

        var next = try XCTUnwrap(controller.inputs)
        next.sections = [makeSection(id: "n0", count: 30), makeSection(id: "n1", count: 30)]
        next.sectionsVersion = 2
        controller.update(next)
        XCTAssertEqual(controller.sections.map(\.id), ["s0"], "the pinch keeps drawing what it began with")
        XCTAssertNotNil(controller.pendingInputs)
        XCTAssertEqual(collectionView.numberOfSections, 1)

        driver.pinchChanged(scale: 0.62, fingers: fingers)
        driver.pinchEnded(velocity: 0)
        XCTAssertFalse(driver.isActive)
        XCTAssertNil(controller.pendingInputs)
        XCTAssertEqual(controller.sections.map(\.id), ["n0", "n1"], "applied once the pinch settled")
        XCTAssertEqual(collectionView.numberOfSections, 2)
        XCTAssertEqual(controller.tier, .fiveColumns, "the data that waited does not undo the pinch's tier")
    }

    /// Without Reduce Motion the canvas glides to the settled tier, the
    /// grid does not scroll meanwhile, and the canvas steps aside with the
    /// photo under the fingers.
    func testWithMotionTheCanvasGlidesThenStepsAside() throws {
        let controller = try makeGrid(sectionSizes: [200], tier: .threeColumns, reduceMotion: false)
        let collectionView: UICollectionView = controller.collectionView
        collectionView.setContentOffset(CGPoint(x: 0, y: 2_000), animated: false)
        collectionView.layoutIfNeeded()
        let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.height * 0.45)
        let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
        let anchor = try XCTUnwrap(controller.layout.geometry.anchor(at: contentPoint))
        let driver: MomentsGridPinchDriver = controller.pinch
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        driver.pinchChanged(scale: 0.62, fingers: fingers)
        driver.pinchEnded(velocity: 0)

        XCTAssertTrue(driver.isActive, "the canvas glides to the settled tier")
        XCTAssertFalse(driver.canvas.shownLayers.isEmpty)
        XCTAssertFalse(collectionView.panGestureRecognizer.isEnabled, "no scrolling under the gliding canvas")
        XCTAssertEqual(controller.layout.geometry.tier, .fiveColumns, "the grid is laid out underneath already")

        let deadline = Date().addingTimeInterval(3)
        while driver.isActive, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(driver.isActive, "the glide ends")
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty, "the canvas steps aside")
        XCTAssertTrue(collectionView.panGestureRecognizer.isEnabled)
        XCTAssertEqual(controller.tier, .fiveColumns)
        let settledY: CGFloat = controller.layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
        XCTAssertEqual(settledY, fingers.y, accuracy: 1, "the photo stays under the fingers")
    }

    /// The pinched photo rests in the column under the fingers, wherever its
    /// number would put it, back and forth too; once its chapter is scrolled
    /// away that chapter starts at the left again and nothing on screen moves
    /// (maple 2026-12-22, "it always goes to the left").
    func testAPinchedPhotoKeepsItsColumnUntilItsChapterIsScrolledAway() throws {
        let controller = try makeGrid(sectionSizes: [11, 12, 120, 120], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let photo = MomentsGridAnchor(section: 1, item: 5, fraction: CGPoint(x: 0.5, y: 0.5))
        func onScreen(_ anchor: MomentsGridAnchor) -> CGPoint {
            let point: CGPoint = controller.layout.geometry.point(of: anchor)
            return CGPoint(x: point.x, y: point.y - collectionView.contentOffset.y)
        }
        let before: MomentsGridGeometry = controller.layout.geometry
        collectionView.setContentOffset(CGPoint(x: 0, y: before.point(of: photo).y - 400), animated: false)
        for (scale, target) in [(0.62, MomentsGridZoomTier.fiveColumns), (0.54, .nineColumns), (1.85, .fiveColumns), (1.7, .threeColumns), (0.62, .fiveColumns)] {
            let fingers: CGPoint = onScreen(photo)
            controller.pinch.pinchBegan(at: controller.layout.geometry.point(of: photo), fingers: fingers)
            controller.pinch.pinchChanged(scale: scale, fingers: fingers)
            controller.pinch.pinchEnded(velocity: 0)
            XCTAssertEqual(controller.tier, target)
            let half: Double = (controller.layout.geometry.tileSide + target.gridSpacing) / 2
            XCTAssertLessThanOrEqual(abs(Double(onScreen(photo).x - fingers.x)), half + 0.01, "to \(target)")
        }
        let blanks: Int = try XCTUnwrap(controller.lead).blanks
        XCTAssertGreaterThan(blanks, 0)
        XCTAssertEqual(
            collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 1))?.frame,
            controller.layout.geometry.itemFrame(section: 1, item: 0)
        )

        // Still in sight: the empty places stay.
        controller.scrollViewDidEndDecelerating(collectionView)
        XCTAssertEqual(controller.lead?.blanks, blanks)

        let below = MomentsGridAnchor(section: 2, item: 80, fraction: .zero)
        collectionView.setContentOffset(CGPoint(x: 0, y: controller.layout.geometry.point(of: below).y - 300), animated: false)
        collectionView.layoutIfNeeded()
        let shown: CGPoint = onScreen(below)
        controller.scrollViewDidEndDecelerating(collectionView)
        XCTAssertNil(controller.lead)
        XCTAssertEqual(onScreen(below).x, shown.x, accuracy: 0.01)
        XCTAssertEqual(onScreen(below).y, shown.y, accuracy: 0.5, "nothing on screen moves")
        XCTAssertEqual(Double(controller.layout.geometry.itemFrame(section: 1, item: 0).minX), 2, accuracy: 0.01)
    }

    /// The fingers wander sideways after the tier first showed: the photo
    /// rests in the column under them where they lifted.
    func testAPinchedPhotoRestsWhereTheFingersLift() throws {
        let controller = try makeGrid(sectionSizes: [11, 12, 120], tier: .threeColumns, reduceMotion: false)
        let photo = MomentsGridAnchor(section: 1, item: 3, fraction: CGPoint(x: 0.5, y: 0.5))
        let content: CGPoint = controller.layout.geometry.point(of: photo)
        let landed = CGPoint(x: content.x, y: content.y - controller.collectionView.contentOffset.y)
        controller.pinch.pinchBegan(at: content, fingers: landed)
        controller.pinch.pinchChanged(scale: 0.45, fingers: landed)
        let lifted = CGPoint(x: landed.x + 200, y: landed.y)
        controller.pinch.pinchChanged(scale: 0.34, fingers: lifted)
        controller.pinch.pinchEnded(velocity: 0)
        XCTAssertEqual(controller.tier, .nineColumns)
        let geometry: MomentsGridGeometry = controller.layout.geometry
        let half: Double = (geometry.tileSide + MomentsGridZoomTier.nineColumns.gridSpacing) / 2
        XCTAssertLessThanOrEqual(abs(Double(geometry.point(of: photo).x - lifted.x)), half + 0.01)
        controller.pinch.cancelIfActive()
    }

    /// A finger that is down noted where it landed in the content, so the
    /// empty places wait for it to lift; a filter's list starts at the left.
    func testALeadWaitsForTheFingerAndGoesWithAFilter() throws {
        let controller = try makeGrid(sectionSizes: [11, 12, 120, 120], tier: .threeColumns)
        func leave() {
            controller.adoptTier(.fiveColumns, lead: GridLead(sectionID: "s1", columns: 5, blanks: 4))
            controller.collectionView.layoutIfNeeded()
        }
        leave()
        let recognizer = try XCTUnwrap(controller.pinch.recognizer)
        let below = MomentsGridAnchor(section: 2, item: 80, fraction: .zero)
        controller.collectionView.setContentOffset(CGPoint(x: 0, y: controller.layout.geometry.point(of: below).y), animated: false)
        controller.collectionView.layoutIfNeeded()
        let touch = UITouch()
        recognizer.touchesBegan([touch], with: UIEvent())
        controller.scrollViewDidEndDecelerating(controller.collectionView)
        XCTAssertNotNil(controller.lead, "a finger is down")
        recognizer.touchesEnded([touch], with: UIEvent())
        controller.scrollViewDidEndDecelerating(controller.collectionView)
        XCTAssertNil(controller.lead)

        leave()
        var next: MomentsGridController.Inputs = try XCTUnwrap(controller.inputs)
        next.tier = .fiveColumns
        next.sectionsVersion += 1
        controller.update(next)
        XCTAssertNotNil(controller.lead, "photos arriving change nothing")
        next.sectionsVersion += 1
        next.listKey = 1
        controller.update(next)
        XCTAssertNil(controller.lead)
    }

    /// A cell the collection view made ahead of time, before the photos on
    /// screen were refreshed, shows the latest data when it comes on screen
    /// (review of #585).
    func testACellMadeAheadShowsTheLatestDataWhenItComesOnScreen() throws {
        let controller = try makeGrid(sectionSizes: [40], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        var next = try XCTUnwrap(controller.inputs)
        next.sectionsVersion = 2
        controller.update(next)
        let early = MomentsPhotoCell(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        early.configuredVersion = 1
        controller.collectionView(collectionView, willDisplay: early, forItemAt: IndexPath(item: 39, section: 0))
        XCTAssertEqual(early.configuredVersion, 2)
        XCTAssertEqual(early.tile.photoID, "s0-39")
    }

    /// Two fingers on two photos, not (yet) seen as a pinch: whether the
    /// second one's photo is picked while both are down or as they lift, it
    /// does not open; the next tap does.
    func testTheSecondOfTwoFingersLiftingIsNoTap() throws {
        let router = PhoneRouter()
        let controller = try makeGrid(sectionSizes: [12], tier: .threeColumns, router: router)
        let recognizer = try XCTUnwrap(controller.pinch.recognizer)
        let first = UITouch()
        let second = UITouch()
        recognizer.touchesBegan([first], with: UIEvent())
        XCTAssertFalse(recognizer.isTapFromTwoTouches, "one finger is a tap")
        recognizer.touchesBegan([second], with: UIEvent())
        for _ in 0..<30 {
            recognizer.touchesMoved([first, second], with: UIEvent())
        }
        XCTAssertFalse(controller.pinch.isActive, "not seen as a pinch")
        controller.collectionView(controller.collectionView, didSelectItemAt: IndexPath(item: 4, section: 0))
        XCTAssertTrue(router.momentsPath.isEmpty, "both fingers are down")
        recognizer.touchesEnded([first], with: UIEvent())
        recognizer.touchesEnded([second], with: UIEvent())
        controller.collectionView(controller.collectionView, didSelectItemAt: IndexPath(item: 4, section: 0))
        XCTAssertTrue(router.momentsPath.isEmpty)

        RunLoop.main.run(until: Date().addingTimeInterval(MomentsGridPinchPolicy.postPinchTapSuppressionInterval + 0.05))
        controller.collectionView(controller.collectionView, didSelectItemAt: IndexPath(item: 4, section: 0))
        XCTAssertEqual(router.momentsPath, [.photo("s0-4", memoryID: nil)])
    }

    /// Deep inside a 4,080-photo library, pinching across every tier keeps the
    /// anchor photo under the two-finger midpoint (well within half a tile)
    /// and updates the collection view in a single anchored layout pass via
    /// `MomentsGridLayout.targetContentOffset(forProposedContentOffset:)`.
    func testLargeLibraryPinchKeepsAnchorWithinHalfTileAcrossTiersAndUsesSingleLayoutPass() throws {
        let controller = try makeGrid(sectionSizes: Array(repeating: 120, count: 34), tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let anchorIndexPath = IndexPath(item: 42, section: 15)
        let initialFrame: CGRect = controller.layout.geometry.itemFrame(
            section: anchorIndexPath.section,
            item: anchorIndexPath.item
        )
        let startViewportY: CGFloat = collectionView.bounds.height * 0.48
        collectionView.setContentOffset(
            CGPoint(x: 0, y: initialFrame.midY - startViewportY),
            animated: false
        )
        collectionView.layoutIfNeeded()

        let driver: MomentsGridPinchDriver = controller.pinch
        let sequence: [(scale: Double, target: MomentsGridZoomTier, fingerShiftY: CGFloat)] = [
            (0.62, .fiveColumns, 0),
            (0.54, .nineColumns, -28),
            (1.85, .fiveColumns, 34),
            (1.70, .threeColumns, -20),
            (3.05, .oneColumn, 15),
            (0.35, .threeColumns, -30),
            (0.34, .nineColumns, 25),
            (2.85, .threeColumns, 0),
        ]

        var currentY: CGFloat = startViewportY
        for step in sequence {
            let beforeFrame: CGRect = controller.layout.geometry.itemFrame(
                section: anchorIndexPath.section,
                item: anchorIndexPath.item
            )
            let contentPoint = CGPoint(x: beforeFrame.midX, y: beforeFrame.midY)
            let startFingers = CGPoint(
                x: contentPoint.x - collectionView.contentOffset.x,
                y: contentPoint.y - collectionView.contentOffset.y
            )
            let endFingers = CGPoint(x: startFingers.x, y: currentY + step.fingerShiftY)

            // Verify `targetContentOffset(forProposedContentOffset:)` returns
            // the exact anchored offset while a pending anchor is set.
            let anchor = try XCTUnwrap(controller.layout.geometry.anchor(at: contentPoint))
            XCTAssertEqual(anchor.section, anchorIndexPath.section)
            XCTAssertEqual(anchor.item, anchorIndexPath.item)

            let passesBefore: Int = controller.layout.layoutAttributesPassCount
            driver.pinchBegan(at: contentPoint, fingers: startFingers)
            driver.pinchChanged(scale: step.scale, fingers: endFingers)
            driver.pinchEnded(velocity: 0)

            XCTAssertEqual(controller.tier, step.target)
            XCTAssertNil(controller.layout.pendingAnchor, "pending anchor must clear after layout adopts the tier")
            let passesAdded: Int = controller.layout.layoutAttributesPassCount - passesBefore
            XCTAssertLessThanOrEqual(
                passesAdded,
                1,
                "changing to \(step.target.columnCount) columns should lay out at the anchored offset in one pass"
            )

            let afterFrame: CGRect = controller.layout.geometry.itemFrame(
                section: anchorIndexPath.section,
                item: anchorIndexPath.item
            )
            let settledMidY: CGFloat = afterFrame.midY - collectionView.contentOffset.y
            let halfTile: CGFloat = afterFrame.height * 0.5
            XCTAssertLessThan(
                abs(settledMidY - endFingers.y),
                halfTile,
                "anchor drifted past half a tile on ->\(step.target.columnCount)"
            )
            XCTAssertEqual(settledMidY, endFingers.y, accuracy: 1.0)
            currentY = settledMidY
        }

        // Direct verification of `MomentsGridLayout.targetContentOffset`.
        let anchor = MomentsGridAnchor(
            section: anchorIndexPath.section,
            item: anchorIndexPath.item,
            fraction: CGPoint(x: 0.5, y: 0.5)
        )
        let wantedY: CGFloat = 412
        controller.layout.tier = .nineColumns
        controller.layout.rebuild(keeping: anchor, atViewportY: wantedY)
        controller.layout.prepareGeometryIfNeeded(width: collectionView.bounds.width)
        let targetOffset: CGPoint = controller.layout.targetContentOffset(
            forProposedContentOffset: collectionView.contentOffset
        )
        let expectedOffset: CGPoint = controller.layout.anchoredContentOffset(
            for: anchor,
            atViewportY: wantedY,
            in: collectionView
        )
        XCTAssertEqual(targetOffset.x, expectedOffset.x, accuracy: 0.5)
        XCTAssertEqual(targetOffset.y, expectedOffset.y, accuracy: 0.5)
        controller.layout.clearPendingAnchor()
    }

    /// Late `.began` (scale already moved from 1) still settles on the target
    /// tier with the touched photo anchored at `fingers`; interrupting an
    /// in-flight glide maps the touch through the visible canvas back to the
    /// photo visually under the fingers; and `twoFingerViewportMidpoint` stays
    /// nil when fewer than two touches are live.
    func testPinchHonorsInitialScaleAndCanvasVisualAnchorOnGlideInterrupt() throws {
        let controller = try makeGrid(sectionSizes: Array(repeating: 120, count: 34), tier: .threeColumns, reduceMotion: false)
        let collectionView: UICollectionView = controller.collectionView
        let targetPath = IndexPath(item: 60, section: 12)
        let tileFrame: CGRect = controller.layout.geometry.itemFrame(section: targetPath.section, item: targetPath.item)
        let initialY: CGFloat = 430
        collectionView.setContentOffset(CGPoint(x: 0, y: tileFrame.midY - initialY), animated: false)
        collectionView.layoutIfNeeded()

        let driver: MomentsGridPinchDriver = controller.pinch
        let recognizer: MomentsGridPinchRecognizer = try XCTUnwrap(driver.recognizer)
        XCTAssertNil(recognizer.twoFingerViewportMidpoint, "no live touches -> midpoint must be nil")
        XCTAssertEqual(MomentsGridPinchRecognizer.releaseVelocity(read: -10, stillBeforeLift: 0.1), 0)
        XCTAssertEqual(MomentsGridPinchRecognizer.releaseVelocity(read: -10, stillBeforeLift: 0.02), -10)

        // Simulate a late `.began` where UIKit already accumulated scale=0.62
        // and the fingers moved up 40 pt, followed immediately by `.ended`.
        let contentPoint = CGPoint(x: tileFrame.midX, y: tileFrame.midY)
        let movedFingers = CGPoint(x: tileFrame.midX - collectionView.contentOffset.x, y: initialY - 40)
        driver.pinchBegan(at: contentPoint, fingers: movedFingers, initialScale: 0.62)
        driver.pinchEnded(velocity: 0)
        XCTAssertTrue(driver.isActive, "with motion on, the canvas should now be gliding to 5 columns")
        XCTAssertEqual(controller.tier, .fiveColumns)

        // Mid-glide: `visualContentPointOnCanvas(for:)` must map the current
        // canvas anchor screen position back to the exact anchor photo.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(driver.isActive)
        let mapped = try XCTUnwrap(driver.visualContentPointOnCanvas(for: movedFingers))
        let mappedAnchor = try XCTUnwrap(controller.layout.geometry.anchor(at: mapped))
        XCTAssertEqual(mappedAnchor.section, targetPath.section)
        XCTAssertEqual(mappedAnchor.item, targetPath.item)

        // Wait for glide to settle and verify final anchor accuracy.
        let deadline = Date().addingTimeInterval(3)
        while driver.isActive, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(driver.isActive)
        let settledFrame: CGRect = controller.layout.geometry.itemFrame(section: targetPath.section, item: targetPath.item)
        let settledY: CGFloat = settledFrame.midY - collectionView.contentOffset.y
        XCTAssertEqual(settledY, movedFingers.y, accuracy: 1.0)
    }

    func testEffectiveScalePreservesSpanAcrossHysteresisAndSettlesFiveToThreeWithoutOvershoot() throws {
        // Spreading 50 -> 100 pt preserves the true 2.0x ratio even when UIKit's
        // hysteresis or coalesced `.began` reports scale = 1.0 or 1.67.
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 1.0, initialSpan: 50, currentSpan: 100),
            2.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 1.16, initialSpan: 50, currentSpan: 70),
            1.4,
            accuracy: 0.0001
        )
        // Closing 90 -> 54 pt preserves the true 0.6x ratio symmetrically.
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 0.66, initialSpan: 90, currentSpan: 54),
            0.6,
            accuracy: 0.0001
        )
        // Too-close initial fingers (< minimumSpanForRatio) or missing spans fall back to UIKit's scale.
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 1.35, initialSpan: 10, currentSpan: 30),
            1.35,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 1.25, initialSpan: nil, currentSpan: 80),
            1.25,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveScale(recognizerScale: 0, initialSpan: nil, currentSpan: nil),
            1.0,
            accuracy: 0.0001
        )

        // Scale-invariant release velocity normalizes UIKit's `d(scale)/dt` by
        // `scale`, drops stale velocity after a >= 45 ms held pause, and bounds
        // wall-clock coalescing spikes by the real touch-timestamp log-span rate.
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: 1.54,
                scale: 2.0,
                stillBeforeLift: 0.02,
                spanLogVelocity: 1.0
            ),
            1.54 / 2.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: 10.0,
                scale: 2.0,
                stillBeforeLift: 0.02,
                spanLogVelocity: 0.95
            ),
            0.95,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: 1.54,
                scale: 2.0,
                stillBeforeLift: 0.05,
                spanLogVelocity: 1.0
            ),
            0,
            accuracy: 0.0001
        )

        // Drive a 5 -> 3 spread through the controller: even with a coalesced
        // `.began` scale and residual positive velocity, the grid settles on 3
        // columns (neither stuck at 5 nor overshooting to 1).
        let controller = try makeGrid(sectionSizes: [200], tier: .fiveColumns, reduceMotion: true)
        let collectionView: UICollectionView = controller.collectionView
        let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
        let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
        let scale: Double = MomentsGridPinchRecognizer.effectiveScale(
            recognizerScale: 1.0,
            initialSpan: 50,
            currentSpan: 100
        )
        let releaseVel: Double = MomentsGridPinchRecognizer.effectiveReleaseVelocity(
            read: 1.54,
            scale: max(1.67, scale),
            stillBeforeLift: 0.02,
            spanLogVelocity: 1.0
        )
        controller.pinch.pinchBegan(at: contentPoint, fingers: fingers, initialScale: scale)
        controller.pinch.pinchEnded(velocity: releaseVel)
        XCTAssertEqual(controller.tier, .threeColumns)
        XCTAssertEqual(collectionView.accessibilityValue, "3")
    }

    func testClosingReleaseVelocityDoesNotAmplifySlowPinchesAndKeepsFastFlicks() throws {
        // Closing (`scale < 1`) must not divide by `scale` and amplify slow
        // pinches past `MomentsGridPinchPolicy.flickVelocity`, while still
        // bounding wall-clock coalescing spikes by `spanLogVelocity`.
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: -0.53,
                scale: 0.60,
                stillBeforeLift: 0.02,
                spanLogVelocity: -0.83
            ),
            -0.53,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: -0.46,
                scale: 0.35,
                stillBeforeLift: 0.02,
                spanLogVelocity: -1.24
            ),
            -0.46,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: -0.48,
                scale: 0.56,
                stillBeforeLift: 0.02,
                spanLogVelocity: -0.86
            ),
            -0.48,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: -10.2,
                scale: 0.60,
                stillBeforeLift: 0.02,
                spanLogVelocity: -1.33
            ),
            -1.33,
            accuracy: 0.0001
        )

        func driveClosingPinch(
            from startTier: MomentsGridZoomTier,
            scale: Double,
            readVelocity: Double,
            spanLogVelocity: Double
        ) throws -> MomentsGridZoomTier {
            let controller = try makeGrid(sectionSizes: [200], tier: startTier, reduceMotion: true)
            let collectionView: UICollectionView = controller.collectionView
            let fingers = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
            let contentPoint = CGPoint(x: fingers.x, y: fingers.y + collectionView.contentOffset.y)
            let releaseVel: Double = MomentsGridPinchRecognizer.effectiveReleaseVelocity(
                read: readVelocity,
                scale: scale,
                stillBeforeLift: 0.02,
                spanLogVelocity: spanLogVelocity
            )
            controller.pinch.pinchBegan(at: contentPoint, fingers: fingers, initialScale: scale)
            controller.pinch.pinchEnded(velocity: releaseVel)
            return controller.tier
        }

        // Slow closes must settle on the single adjacent tier rather than
        // overshooting two tiers (`1 -> 5` or `3 -> 9`).
        XCTAssertEqual(
            try driveClosingPinch(from: .oneColumn, scale: 0.35, readVelocity: -0.46, spanLogVelocity: -1.24),
            .threeColumns
        )
        XCTAssertEqual(
            try driveClosingPinch(from: .threeColumns, scale: 0.60, readVelocity: -0.53, spanLogVelocity: -0.83),
            .fiveColumns
        )
        XCTAssertEqual(
            try driveClosingPinch(from: .fiveColumns, scale: 0.56, readVelocity: -0.48, spanLogVelocity: -0.86),
            .nineColumns
        )

        // Fast closing flicks before the midpoint must still step one tier.
        XCTAssertEqual(
            try driveClosingPinch(from: .oneColumn, scale: 0.70, readVelocity: -1.75, spanLogVelocity: -2.20),
            .threeColumns
        )
        XCTAssertEqual(
            try driveClosingPinch(from: .threeColumns, scale: 0.85, readVelocity: -1.21, spanLogVelocity: -1.40),
            .fiveColumns
        )
        XCTAssertEqual(
            try driveClosingPinch(from: .fiveColumns, scale: 0.85, readVelocity: -1.20, spanLogVelocity: -1.40),
            .nineColumns
        )
    }

    /// Item #12: pressing a Moments photo tile keeps its transform at identity
    /// (no 0.965 press-shrink), matching Apple Photos.
    func testPressingATileDoesNotShrinkIt() throws {
        let controller = try makeGrid(sectionSizes: [12], tier: .threeColumns, reduceMotion: false)
        let collectionView: UICollectionView = controller.collectionView
        let cell = try XCTUnwrap(
            collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MomentsPhotoCell
        )
        XCTAssertEqual(cell.tile.transform, .identity)
        cell.isHighlighted = true
        XCTAssertEqual(cell.tile.transform, .identity, "pressing a tile must not shrink it")
        cell.isHighlighted = false
        XCTAssertEqual(cell.tile.transform, .identity)
    }

    /// Item #9: selection mode toggles individual tiles without opening photos
    /// or stepping down from 9 columns, disables the long-press menu, and
    /// enables system two-finger multiple selection.
    func testSelectionModeTapTogglesSelectionBlocksOpenAndLongPressMenu() throws {
        let router = PhoneRouter()
        var reported: [Set<String>] = []
        let controller = try makeGrid(sectionSizes: [30], tier: .nineColumns, router: router)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.onSelectionChange = { reported.append($0) }
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let path = IndexPath(item: 4, section: 0)
        XCTAssertTrue(collectionView.allowsMultipleSelection)
        XCTAssertTrue(controller.collectionView(collectionView, shouldBeginMultipleSelectionInteractionAt: path))
        XCTAssertNil(
            controller.collectionView(collectionView, contextMenuConfigurationForItemsAt: [path], point: .zero),
            "long-press context menu must be disabled while selecting"
        )

        controller.collectionView(collectionView, didSelectItemAt: path)
        XCTAssertEqual(controller.tier, .nineColumns, "tapping in 9-column selection mode must not step down to 5")
        XCTAssertTrue(router.momentsPath.isEmpty, "tapping in selection mode must not open a photo")
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-4"])
        XCTAssertEqual(reported.last, ["s0-4"])
        let cell = try XCTUnwrap(collectionView.cellForItem(at: path) as? MomentsPhotoCell)
        XCTAssertTrue(cell.tile.isTileSelected)
        XCTAssertTrue(cell.accessibilityTraits.contains(.selected))

        controller.collectionView(collectionView, didDeselectItemAt: path)
        XCTAssertTrue(controller.selectedPhotoIDs.isEmpty)
        XCTAssertEqual(reported.last, [])
        XCTAssertFalse(cell.tile.isTileSelected)
    }

    /// Item #9: one-finger horizontal slide-select takes priority over vertical
    /// scroll and sideways-swipe guards while selecting, selects a continuous
    /// range, reverts tiles on backtrack, and auto-scrolls when held near the
    /// bottom edge while extending the selection.
    func testOneFingerSlideSelectSweepsRevertsAndAutoScrollsNearBottomEdge() throws {
        var reported: [Set<String>] = []
        let controller = try makeGrid(sectionSizes: [60], tier: .threeColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.bottomSelectionInset = 76
        next.onSelectionChange = { reported.append($0) }
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let driver: MomentsGridSelectionDriver = controller.selectionDriver
        let pan = try XCTUnwrap(driver.panRecognizer)
        XCTAssertEqual(pan.name, MomentsGridSelectionDriver.recognizerName)
        XCTAssertTrue(pan.isEnabled)
        XCTAssertTrue(driver.gestureRecognizer(pan, shouldBeRequiredToFailBy: collectionView.panGestureRecognizer))
        let guardView = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        PhoneSidewaysSwipeGuard.attach(to: guardView)
        let sideways = try XCTUnwrap(guardView.gestureRecognizers?.first { $0.name == "moments.sidewaysSwipeGuard" })
        XCTAssertTrue(driver.gestureRecognizer(pan, shouldBeRequiredToFailBy: sideways))

        // Sweep horizontally across items 0 -> 1 -> 2 -> 5, then backtrack to 2.
        func center(of item: Int) -> (content: CGPoint, viewport: CGPoint) {
            let f: CGRect = controller.layout.geometry.itemFrame(section: 0, item: item)
            let c = CGPoint(x: f.midX, y: f.midY)
            return (c, CGPoint(x: c.x - collectionView.contentOffset.x, y: c.y - collectionView.contentOffset.y))
        }
        let p0 = center(of: 0)
        let p5 = center(of: 5)
        let p2 = center(of: 2)
        driver.beginSlideSelection(atContentPoint: p0.content, viewportPoint: p0.viewport)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0"])

        driver.updateSlideSelection(atContentPoint: p5.content, viewportPoint: p5.viewport)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2", "s0-3", "s0-4", "s0-5"])

        driver.updateSlideSelection(atContentPoint: p2.content, viewportPoint: p2.viewport)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"])

        // Hold finger inside the bottom edge auto-scroll hot zone (above the 76pt bar).
        let bottomEdgeY: CGFloat = collectionView.bounds.height - collectionView.adjustedContentInset.bottom - 10
        let edgeViewport = CGPoint(x: p2.viewport.x, y: bottomEdgeY)
        let edgeContent = CGPoint(
            x: edgeViewport.x + collectionView.contentOffset.x,
            y: edgeViewport.y + collectionView.contentOffset.y
        )
        let beforeOffsetY: CGFloat = collectionView.contentOffset.y
        let countBeforeScroll: Int = controller.selectedPhotoIDs.count
        driver.updateSlideSelection(atContentPoint: edgeContent, viewportPoint: edgeViewport)
        var didMove = false
        for _ in 0..<25 {
            if driver.stepAutoScroll(deltaTime: 0.02) {
                didMove = true
            }
        }
        driver.endSlideSelection()
        XCTAssertTrue(didMove, "holding near the bottom edge must auto-scroll")
        XCTAssertGreaterThan(collectionView.contentOffset.y, beforeOffsetY + 100)
        XCTAssertGreaterThan(controller.selectedPhotoIDs.count, countBeforeScroll, "auto-scrolling must keep extending selection")
        XCTAssertEqual(reported.last, controller.selectedPhotoIDs)
    }

    /// M2 regression: selecting all photos and scrolling to an offscreen tile
    /// keeps UIKit selection synced via `willDisplay` and guarantees the very
    /// first tap deselects it (and `shouldDeselectItemAt` honors pinch guard).
    func testOffscreenSelectedTileDeselectsOnFirstTapAndRespectsPinchTapGuard() throws {
        var reported: [Set<String>] = []
        let controller = try makeGrid(sectionSizes: [180], tier: .threeColumns)
        let allIDs: Set<String> = Set((0..<180).map { "s0-\($0)" })
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.selectedPhotoIDs = allIDs
        next.onSelectionChange = { reported.append($0) }
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let deepPath = IndexPath(item: 150, section: 0)
        let deepFrame: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 150)
        collectionView.setContentOffset(CGPoint(x: 0, y: max(0, deepFrame.midY - 300)), animated: false)
        collectionView.layoutIfNeeded()

        let deepCell = try XCTUnwrap(collectionView.cellForItem(at: deepPath) as? MomentsPhotoCell)
        XCTAssertTrue(deepCell.tile.isTileSelected)
        XCTAssertTrue(deepCell.isSelected, "willDisplay must sync cell.isSelected for offscreen selected tiles")
        XCTAssertTrue(
            (collectionView.indexPathsForSelectedItems ?? []).contains(deepPath),
            "willDisplay must sync UICollectionView.indexPathsForSelectedItems for offscreen selected tiles"
        )
        XCTAssertTrue(controller.collectionView(collectionView, shouldDeselectItemAt: deepPath))

        // Even if UIKit delivers didSelectItemAt on an already-selected offscreen
        // item (e.g. immediately after reloadData), the first tap still deselects.
        collectionView.deselectItem(at: deepPath, animated: false)
        controller.collectionView(collectionView, didSelectItemAt: deepPath)
        XCTAssertEqual(controller.selectedPhotoIDs.count, 179)
        XCTAssertFalse(controller.selectedPhotoIDs.contains("s0-150"))
        XCTAssertEqual(reported.count, 1)
        XCTAssertFalse(deepCell.tile.isTileSelected)
    }

    /// M4 regression: anchoring on `touchesBegan` rather than delayed `.began`
    /// prevents skipping tile 0 and prevents inverting deselect polarity when
    /// dragging from a selected tile's trailing edge.
    func testSlideSelectionAnchorsOnLandingTileAndPreservesDeselectPolarity() throws {
        let controller = try makeGrid(sectionSizes: [12], tier: .threeColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.selectedPhotoIDs = ["s0-0"]
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let driver: MomentsGridSelectionDriver = controller.selectionDriver
        let f0: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 0)
        let f1: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 1)
        let f2: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 2)
        func vp(_ c: CGPoint) -> CGPoint {
            CGPoint(x: c.x - collectionView.contentOffset.x, y: c.y - collectionView.contentOffset.y)
        }

        // Case 1: Tile 0 is selected; touch lands at tile 0 trailing edge, pan
        // `.began` arrives only after crossing into tile 1. Must deselect, not select.
        let start0 = CGPoint(x: f0.maxX - 6, y: f0.midY)
        let moved1 = CGPoint(x: f1.minX + 12, y: f1.midY)
        let moved2 = CGPoint(x: f2.midX, y: f2.midY)
        driver.beginSlideSelection(
            atContentPoint: start0,
            viewportPoint: vp(start0),
            currentContentPoint: moved1,
            currentViewportPoint: vp(moved1)
        )
        driver.updateSlideSelection(atContentPoint: moved2, viewportPoint: vp(moved2))
        driver.endSlideSelection()
        XCTAssertEqual(controller.selectedPhotoIDs, [], "starting on selected tile 0 must deselect rather than inverting polarity")

        // Case 2: Unselected start at tile 0 trailing edge with `.began` inside tile 1
        // must still include tile 0 through tile 2.
        driver.beginSlideSelection(
            atContentPoint: start0,
            viewportPoint: vp(start0),
            currentContentPoint: moved1,
            currentViewportPoint: vp(moved1)
        )
        driver.updateSlideSelection(atContentPoint: moved2, viewportPoint: vp(moved2))
        driver.endSlideSelection()
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"])
    }

    /// M5 regression: mid-drag sync updates rebase the active drag session so
    /// newly inserted photos are swept cleanly and deleted IDs never resurrect.
    func testMidDragSyncRebasesSessionForNewPhotosAndPrunesDeletedIDs() throws {
        let controller = try makeGrid(sectionSizes: [10], tier: .threeColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.selectedPhotoIDs = ["s0-8"]
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let driver: MomentsGridSelectionDriver = controller.selectionDriver
        func point(of item: Int) -> (content: CGPoint, viewport: CGPoint) {
            let f: CGRect = controller.layout.geometry.itemFrame(section: 0, item: item)
            let c = CGPoint(x: f.midX, y: f.midY)
            return (c, CGPoint(x: c.x - collectionView.contentOffset.x, y: c.y - collectionView.contentOffset.y))
        }

        // Start dragging on s0-0 while s0-8 is in baselineSelection.
        let start = point(of: 0)
        driver.beginSlideSelection(atContentPoint: start.content, viewportPoint: start.viewport)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-8"])

        // Mid-drag background sync inserts new-sync-0 at index 0 and deletes s0-8.
        let originalPhotos: [MomentsPhotoEntry] = try XCTUnwrap(controller.sections.first?.photos)
        let syncedPhoto = MomentsPhotoEntry(
            id: "new-sync-0",
            chapterID: "s0",
            chapterName: "Chapter s0",
            title: "",
            date: nil,
            isVideo: false,
            isFavorite: false,
            writers: nil,
            placeNames: [],
            memoryTexts: [],
            commentTexts: []
        )
        let updatedPhotos: [MomentsPhotoEntry] = [syncedPhoto] + originalPhotos.filter { $0.id != "s0-8" }
        var updatedInputs = try XCTUnwrap(controller.inputs)
        updatedInputs.sections = [
            MomentsGridSection(
                id: "s0",
                chapterID: "s0",
                title: "Chapter s0",
                startDate: nil,
                endDate: nil,
                isShared: true,
                photos: updatedPhotos
            )
        ]
        updatedInputs.sectionsVersion = 2
        updatedInputs.selectedPhotoIDs = ["s0-0"]
        controller.update(updatedInputs)
        controller.collectionView.layoutIfNeeded()

        // Sweep to index 0 (new-sync-0), then onward to index 3 (s0-2).
        let newPoint = point(of: 0)
        driver.updateSlideSelection(atContentPoint: newPoint.content, viewportPoint: newPoint.viewport)
        XCTAssertEqual(controller.selectedPhotoIDs, ["new-sync-0", "s0-0"])

        let onwardPoint = point(of: 3)
        driver.updateSlideSelection(atContentPoint: onwardPoint.content, viewportPoint: onwardPoint.viewport)
        driver.endSlideSelection()
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"])
        XCTAssertFalse(controller.selectedPhotoIDs.contains("s0-8"), "deleted ID must never resurrect from baseline")
    }

    /// M6 regression: slide-select and grid pinch allow simultaneous recognition
    /// and a staggered pinch cancels slide-select while reverting stray picks.
    func testStaggeredPinchRecognizesSimultaneouslyAndRevertsStraySlideSelection() throws {
        let controller = try makeGrid(sectionSizes: [60], tier: .fiveColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.selectedPhotoIDs = ["s0-4"]
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let pan = try XCTUnwrap(controller.selectionDriver.panRecognizer)
        let pinchRecognizer = try XCTUnwrap(controller.pinch.recognizer)
        XCTAssertTrue(
            controller.selectionDriver.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: pinchRecognizer)
        )
        XCTAssertTrue(
            MomentsGridPinchDriver.mayRecognizeSimultaneously(with: pan)
        )

        // First finger drifts horizontally and transiently selects s0-0.
        let f0: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 0)
        let p0 = CGPoint(x: f0.midX, y: f0.midY)
        controller.selectionDriver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0)
        XCTAssertTrue(controller.selectionDriver.isDragging)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-4"])

        // Second finger lands and starts a pinch: drag cancels and s0-0 reverts.
        controller.pinch.pinchBegan(at: p0, fingers: p0, initialScale: 1.0)
        XCTAssertFalse(controller.selectionDriver.isDragging)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-4"])
        controller.pinch.pinchEnded(velocity: 0)

        // Two-finger system multi-select that transiently selects tiles right
        // before a pinch takes over (while fingers are still down) reverts cleanly.
        let controller2 = try makeGrid(sectionSizes: [60], tier: .fiveColumns)
        var next2 = try XCTUnwrap(controller2.inputs)
        next2.isSelecting = true
        next2.selectedPhotoIDs = ["s0-4"]
        controller2.update(next2)
        controller2.collectionView.layoutIfNeeded()
        let p1Path = IndexPath(item: 1, section: 0)
        let p2Path = IndexPath(item: 2, section: 0)
        controller2.collectionView(controller2.collectionView, didBeginMultipleSelectionInteractionAt: p1Path)
        controller2.collectionView(controller2.collectionView, didSelectItemAt: p1Path)
        controller2.collectionView(controller2.collectionView, didSelectItemAt: p2Path)
        XCTAssertEqual(controller2.selectedPhotoIDs, ["s0-1", "s0-2", "s0-4"])

        let f0b: CGRect = controller2.layout.geometry.itemFrame(section: 0, item: 0)
        let p0b = CGPoint(x: f0b.midX, y: f0b.midY)
        controller2.pinch.pinchBegan(at: p0b, fingers: p0b, initialScale: 1.0)
        XCTAssertEqual(controller2.selectedPhotoIDs, ["s0-4"], "pinch takeover must revert transient two-finger multi-select picks")
        controller2.collectionViewDidEndMultipleSelectionInteraction(controller2.collectionView)
        controller2.pinch.pinchEnded(velocity: 0)
    }

    /// R2-M1 & R2-S3 regression: once a one-finger slide-select, Select All, or
    /// two-finger system multi-select finishes cleanly (fingers lifted), an
    /// immediate pinch must never roll back the committed selection. System
    /// two-finger multi-select also reports drag state via `onSlideDragChange`.
    func testCompletedSlideSelectSelectAllAndSystemMultiSelectSurviveImmediatePinch() throws {
        // 1. Completed slide-select (finger lifted) followed immediately by pinch.
        let c1 = try makeGrid(sectionSizes: [30], tier: .threeColumns)
        var in1 = try XCTUnwrap(c1.inputs)
        in1.isSelecting = true
        c1.update(in1)
        c1.collectionView.layoutIfNeeded()
        let f0: CGRect = c1.layout.geometry.itemFrame(section: 0, item: 0)
        let f2: CGRect = c1.layout.geometry.itemFrame(section: 0, item: 2)
        let p0 = CGPoint(x: f0.midX, y: f0.midY)
        let p2 = CGPoint(x: f2.midX, y: f2.midY)
        c1.selectionDriver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0)
        c1.selectionDriver.updateSlideSelection(atContentPoint: p2, viewportPoint: p2)
        c1.selectionDriver.endSlideSelection()
        XCTAssertEqual(c1.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"])

        c1.pinch.pinchBegan(at: p0, fingers: p0, initialScale: 0.65)
        c1.pinch.pinchEnded(velocity: 0)
        XCTAssertEqual(
            c1.selectedPhotoIDs,
            ["s0-0", "s0-1", "s0-2"],
            "completed slide-select must never be rolled back by a subsequent pinch"
        )

        // 2. Slide-select -> external Select All -> immediate pinch keeps all 30.
        let c2 = try makeGrid(sectionSizes: [30], tier: .threeColumns)
        var in2 = try XCTUnwrap(c2.inputs)
        in2.isSelecting = true
        c2.update(in2)
        c2.collectionView.layoutIfNeeded()
        c2.selectionDriver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0)
        c2.selectionDriver.endSlideSelection(preserveInterruptedBaseline: true)
        let all30: Set<String> = Set((0..<30).map { "s0-\($0)" })
        in2.selectedPhotoIDs = all30
        c2.update(in2)
        c2.pinch.pinchBegan(at: p0, fingers: p0, initialScale: 0.65)
        c2.pinch.pinchEnded(velocity: 0)
        XCTAssertEqual(
            c2.selectedPhotoIDs,
            all30,
            "external Select All must clear any prior rollback state before pinching"
        )

        // 3. Completed two-finger system multi-select (fingers lifted) followed
        // immediately by pinch keeps all 4 tiles and reports drag state cleanly.
        let c3 = try makeGrid(sectionSizes: [30], tier: .threeColumns)
        var dragStates: [Bool] = []
        var in3 = try XCTUnwrap(c3.inputs)
        in3.isSelecting = true
        in3.onSlideDragChange = { dragStates.append($0) }
        c3.update(in3)
        c3.collectionView.layoutIfNeeded()
        c3.collectionView(c3.collectionView, didBeginMultipleSelectionInteractionAt: IndexPath(item: 0, section: 0))
        for item in 0..<4 {
            c3.collectionView(c3.collectionView, didSelectItemAt: IndexPath(item: item, section: 0))
        }
        c3.collectionViewDidEndMultipleSelectionInteraction(c3.collectionView)
        XCTAssertEqual(dragStates, [true, false], "two-finger multi-select must report drag state for Show Selected stability")
        XCTAssertEqual(c3.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2", "s0-3"])

        c3.pinch.pinchBegan(at: p0, fingers: p0, initialScale: 0.65)
        c3.pinch.pinchEnded(velocity: 0)
        XCTAssertEqual(
            c3.selectedPhotoIDs,
            ["s0-0", "s0-1", "s0-2", "s0-3"],
            "completed two-finger multi-select must survive an immediate pinch"
        )
    }

    /// S4 & S6 regression: selection mode hides section-header button traits,
    /// stops auto-scroll CADisplayLink at bounds, and clamps touches over chrome.
    func testSelectionModeHidesHeaderButtonTraitAndClampsAutoScrollBounds() throws {
        let controller = try makeGrid(sectionSizes: [60], tier: .threeColumns)
        let collectionView: UICollectionView = controller.collectionView
        let headerPath = IndexPath(item: 0, section: 0)
        let headerBefore = try XCTUnwrap(
            collectionView.supplementaryView(
                forElementKind: MomentsSectionHeaderCell.kind,
                at: headerPath
            ) as? MomentsSectionHeaderCell
        )
        XCTAssertTrue(headerBefore.accessibilityTraits.contains(.button))

        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.bottomSelectionInset = 76
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let headerSelecting = try XCTUnwrap(
            collectionView.supplementaryView(
                forElementKind: MomentsSectionHeaderCell.kind,
                at: headerPath
            ) as? MomentsSectionHeaderCell
        )
        XCTAssertTrue(headerSelecting.accessibilityTraits.contains(.header))
        XCTAssertFalse(headerSelecting.accessibilityTraits.contains(.button), "section headers must not advertise tappability while selecting")

        // Scroll to exact bottom bound and push finger into the bottom bar zone.
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let maxOffsetY: CGFloat = max(
            -insets.top,
            collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
        )
        collectionView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
        collectionView.layoutIfNeeded()

        let driver: MomentsGridSelectionDriver = controller.selectionDriver
        let lastVisibleIndex: Int = 59
        let fLast: CGRect = controller.layout.geometry.itemFrame(section: 0, item: lastVisibleIndex)
        let startContent = CGPoint(x: fLast.midX, y: fLast.midY)
        let startViewport = CGPoint(x: startContent.x, y: startContent.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(atContentPoint: startContent, viewportPoint: startViewport)

        let overBottomBar = CGPoint(x: startViewport.x, y: collectionView.bounds.height - 8)
        let rawBelowBar = CGPoint(x: overBottomBar.x, y: overBottomBar.y + collectionView.contentOffset.y)
        driver.updateSlideSelection(atContentPoint: rawBelowBar, viewportPoint: overBottomBar)
        XCTAssertFalse(driver.stepAutoScroll(deltaTime: 0.02))
        XCTAssertFalse(driver.isAutoScrolling, "displayLink must stop when already at scroll bound")
        driver.endSlideSelection()
    }

    /// SC1 regression: edge auto-scroll ramps gently over the first 120 ms,
    /// resets when leaving/reversing hot zones, reaches the very first/last
    /// photo across header/footer padding without falsely anchoring on empty
    /// chrome, and cancels cleanly if the anchor photo is deleted mid-drag.
    func testSlideSelectionSoftStartRampBoundaryReachAndDeletedAnchorCancel() throws {
        let controller = try makeGrid(sectionSizes: [60], tier: .threeColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.bottomSelectionInset = 76
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let driver: MomentsGridSelectionDriver = controller.selectionDriver

        // 1. Starting a drag on empty section-0 header padding must never falsely anchor tile 0.
        let headerPoint = CGPoint(x: 80, y: 2)
        driver.beginSlideSelection(atContentPoint: headerPoint, viewportPoint: headerPoint)
        XCTAssertEqual(controller.selectedPhotoIDs, [], "drag starting on header padding must not anchor s0-0")
        driver.endSlideSelection()

        // 2. 120 ms soft-start ramp: first frame inside bottom hot zone moves gently (~1.8 pt)
        //    and later frames accelerate to steady depth speed; leaving the hot zone resets the ramp.
        let f0: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 0)
        let p0 = CGPoint(x: f0.midX, y: f0.midY)
        driver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0)
        let bottomEdgeY: CGFloat = collectionView.bounds.height - collectionView.adjustedContentInset.bottom - 2
        let bottomEdgeVP = CGPoint(x: p0.x, y: bottomEdgeY)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: bottomEdgeVP.x, y: bottomEdgeVP.y + collectionView.contentOffset.y),
            viewportPoint: bottomEdgeVP
        )
        let y0: CGFloat = collectionView.contentOffset.y
        XCTAssertTrue(driver.stepAutoScroll(deltaTime: 0.02))
        let firstStepDelta: CGFloat = collectionView.contentOffset.y - y0
        XCTAssertEqual(firstStepDelta, 1.8, accuracy: 0.25, "first tick must start gently at ~90 pt/s")
        for _ in 0..<6 {
            _ = driver.stepAutoScroll(deltaTime: 0.02)
        }
        let yWarm: CGFloat = collectionView.contentOffset.y
        XCTAssertTrue(driver.stepAutoScroll(deltaTime: 0.02))
        let steadyStepDelta: CGFloat = collectionView.contentOffset.y - yWarm
        XCTAssertGreaterThan(steadyStepDelta, firstStepDelta * 4, "after 120 ms auto-scroll must accelerate smoothly")

        // Moving back into the middle resets soft-start elapsed time.
        let middleVP = CGPoint(x: p0.x, y: collectionView.bounds.height * 0.5)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: middleVP.x, y: middleVP.y + collectionView.contentOffset.y),
            viewportPoint: middleVP
        )
        XCTAssertEqual(driver.edgeHoldElapsed, 0, accuracy: 0.0001)
        driver.endSlideSelection()

        // 3. Upward auto-scroll to top bound selects s0-0 even though clamped Y lands on section 0 header.
        let f9: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 9)
        collectionView.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        collectionView.layoutIfNeeded()
        let p9Content = CGPoint(x: f9.midX, y: f9.midY)
        let p9VP = CGPoint(x: p9Content.x, y: p9Content.y - collectionView.contentOffset.y)
        var resetInputs = try XCTUnwrap(controller.inputs)
        resetInputs.selectedPhotoIDs = []
        controller.update(resetInputs)

        driver.beginSlideSelection(atContentPoint: p9Content, viewportPoint: p9VP)
        let topEdgeVP = CGPoint(x: p9VP.x, y: collectionView.adjustedContentInset.top + 1)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: topEdgeVP.x, y: topEdgeVP.y + collectionView.contentOffset.y),
            viewportPoint: topEdgeVP
        )
        for _ in 0..<40 {
            if !driver.stepAutoScroll(deltaTime: 0.02) { break }
        }
        XCTAssertFalse(driver.isAutoScrolling, "displayLink must stop immediately upon hitting top bound")
        XCTAssertTrue(controller.selectedPhotoIDs.contains("s0-0"), "upward edge auto-scroll to top bound must include s0-0")
        driver.endSlideSelection()

        // 4. Downward sweep past the last row into bottom padding selects the very last photo (s0-59).
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let maxOffsetY: CGFloat = max(-insets.top, collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
        collectionView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
        collectionView.layoutIfNeeded()
        let f55: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 55)
        let p55Content = CGPoint(x: f55.midX, y: f55.midY)
        let p55VP = CGPoint(x: p55Content.x, y: p55Content.y - collectionView.contentOffset.y)
        var tailInputs = try XCTUnwrap(controller.inputs)
        tailInputs.selectedPhotoIDs = []
        controller.update(tailInputs)
        driver.beginSlideSelection(atContentPoint: p55Content, viewportPoint: p55VP)
        let belowLastRowContent = CGPoint(x: p55Content.x, y: collectionView.contentSize.height - 1)
        let belowLastRowVP = CGPoint(x: p55VP.x, y: belowLastRowContent.y - collectionView.contentOffset.y)
        driver.updateSlideSelection(atContentPoint: belowLastRowContent, viewportPoint: belowLastRowVP)
        XCTAssertTrue(controller.selectedPhotoIDs.contains("s0-59"), "sweeping into bottom padding must include the last photo")
        driver.endSlideSelection()

        // 5. Deleting the anchor photo mid-drag cancels the active drag instead of inverting polarity.
        collectionView.setContentOffset(CGPoint(x: 0, y: -insets.top), animated: false)
        collectionView.layoutIfNeeded()
        var anchorInputs = try XCTUnwrap(controller.inputs)
        anchorInputs.selectedPhotoIDs = ["s0-1"]
        controller.update(anchorInputs)
        driver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0)
        XCTAssertTrue(driver.isDragging)
        let withoutAnchor: [MomentsPhotoEntry] = try XCTUnwrap(controller.sections.first?.photos).filter { $0.id != "s0-0" }
        anchorInputs.sections = [
            MomentsGridSection(
                id: "s0",
                chapterID: "s0",
                title: "Chapter s0",
                startDate: nil,
                endDate: nil,
                isShared: true,
                photos: withoutAnchor
            )
        ]
        anchorInputs.sectionsVersion += 1
        anchorInputs.selectedPhotoIDs = ["s0-1"]
        controller.update(anchorInputs)
        XCTAssertFalse(driver.isDragging, "deleting the anchor photo mid-drag must cancel the active drag cleanly")
        let f1After: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 0)
        let p1After = CGPoint(x: f1After.midX, y: f1After.midY)
        driver.updateSlideSelection(atContentPoint: p1After, viewportPoint: p1After)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-1"], "further touch events after anchor deletion must not invert s0-1")
    }

    /// SC1 review regression: falsifiable single-tick CADisplayLink stop at
    /// both top and bottom scroll bounds, direct bottom->top hot-zone reversal
    /// resetting soft-start ramp, X-axis and `.began` currentContentPoint
    /// clamping, multi-section inter-section header non-snapping, and empty-grid
    /// rebase cancellation before anchoring.
    func testSlideSelectionSingleTickBoundStopDirectionReversalClampingAndMultiSectionHeaders() throws {
        // 1. Single-tick CADisplayLink immediate stop at both top and bottom bounds.
        let controller = try makeGrid(sectionSizes: [60], tier: .threeColumns)
        var next = try XCTUnwrap(controller.inputs)
        next.isSelecting = true
        next.bottomSelectionInset = 76
        controller.update(next)
        controller.collectionView.layoutIfNeeded()

        let collectionView: UICollectionView = controller.collectionView
        let driver: MomentsGridSelectionDriver = controller.selectionDriver
        let insets: UIEdgeInsets = collectionView.adjustedContentInset
        let minOffsetY: CGFloat = -insets.top
        let maxOffsetY: CGFloat = max(minOffsetY, collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)

        // Start 1 pt below top bound: displayLink starts, ONE tick moves 1 pt to minOffsetY
        // and stops displayLink on that exact same tick (fails if `if reachedBound { stopAutoScroll() }` is removed).
        collectionView.setContentOffset(CGPoint(x: 0, y: minOffsetY + 1.0), animated: false)
        collectionView.layoutIfNeeded()
        let f3: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 3)
        let p3Content = CGPoint(x: f3.midX, y: f3.midY)
        let p3VP = CGPoint(x: p3Content.x, y: p3Content.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(atContentPoint: p3Content, viewportPoint: p3VP)
        let topEdgeVP = CGPoint(x: p3VP.x, y: insets.top + 1)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: topEdgeVP.x, y: topEdgeVP.y + collectionView.contentOffset.y),
            viewportPoint: topEdgeVP
        )
        XCTAssertTrue(driver.isAutoScrolling, "displayLink must start when 1 pt from top bound")
        let movedTop: Bool = driver.stepAutoScroll(deltaTime: 0.02)
        XCTAssertTrue(movedTop, "single tick must move the final 1 pt to top bound")
        XCTAssertEqual(collectionView.contentOffset.y, minOffsetY, accuracy: 0.01)
        XCTAssertFalse(driver.isAutoScrolling, "displayLink must stop on the same tick that reaches top bound")
        driver.endSlideSelection()

        // Start 1 pt above bottom bound: displayLink starts, ONE tick moves 1 pt to maxOffsetY
        // and stops displayLink immediately on that exact tick.
        collectionView.setContentOffset(CGPoint(x: 0, y: maxOffsetY - 1.0), animated: false)
        collectionView.layoutIfNeeded()
        let f54: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 54)
        let p54Content = CGPoint(x: f54.midX, y: f54.midY)
        let p54VP = CGPoint(x: p54Content.x, y: p54Content.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(atContentPoint: p54Content, viewportPoint: p54VP)
        let bottomEdgeVP = CGPoint(x: p54VP.x, y: collectionView.bounds.height - insets.bottom - 1)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: bottomEdgeVP.x, y: bottomEdgeVP.y + collectionView.contentOffset.y),
            viewportPoint: bottomEdgeVP
        )
        XCTAssertTrue(driver.isAutoScrolling, "displayLink must start when 1 pt from bottom bound")
        let movedBottom: Bool = driver.stepAutoScroll(deltaTime: 0.02)
        XCTAssertTrue(movedBottom, "single tick must move the final 1 pt to bottom bound")
        XCTAssertEqual(collectionView.contentOffset.y, maxOffsetY, accuracy: 0.01)
        XCTAssertFalse(driver.isAutoScrolling, "displayLink must stop on the same tick that reaches bottom bound")
        driver.endSlideSelection()

        // 2. Direct bottom -> top hot-zone direction reversal (without passing through middle)
        //    must reset edgeHoldElapsed to 0 and restart upward scroll gently at ~90 pt/s.
        collectionView.setContentOffset(CGPoint(x: 0, y: 260), animated: false)
        collectionView.layoutIfNeeded()
        let f9: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 9)
        let p9Content = CGPoint(x: f9.midX, y: f9.midY)
        let p9VP = CGPoint(x: p9Content.x, y: p9Content.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(atContentPoint: p9Content, viewportPoint: p9VP)
        let downVP = CGPoint(x: p9VP.x, y: collectionView.bounds.height - insets.bottom - 1)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: downVP.x, y: downVP.y + collectionView.contentOffset.y),
            viewportPoint: downVP
        )
        for _ in 0..<7 {
            _ = driver.stepAutoScroll(deltaTime: 0.02)
        }
        XCTAssertEqual(driver.edgeHoldElapsed, MomentsGridAutoScrollPolicy.softStartDuration, accuracy: 0.001)
        let directUpVP = CGPoint(x: p9VP.x, y: insets.top + 1)
        driver.updateSlideSelection(
            atContentPoint: CGPoint(x: directUpVP.x, y: directUpVP.y + collectionView.contentOffset.y),
            viewportPoint: directUpVP
        )
        XCTAssertEqual(driver.edgeHoldElapsed, 0, accuracy: 0.0001, "direct bottom->top reversal must reset soft-start ramp")
        let yBeforeReverseTick: CGFloat = collectionView.contentOffset.y
        XCTAssertTrue(driver.stepAutoScroll(deltaTime: 0.02))
        let reverseTickDelta: CGFloat = yBeforeReverseTick - collectionView.contentOffset.y
        XCTAssertEqual(reverseTickDelta, 1.8, accuracy: 0.25, "first upward tick after reversal must start gently at ~90 pt/s")
        driver.endSlideSelection()

        // 3. X-axis clamping & `.began` currentContentPoint clamping over bottom bar.
        collectionView.setContentOffset(CGPoint(x: 0, y: minOffsetY), animated: false)
        collectionView.layoutIfNeeded()
        var cleanInputs = try XCTUnwrap(controller.inputs)
        cleanInputs.selectedPhotoIDs = []
        controller.update(cleanInputs)

        let f0: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 0)
        let p0 = CGPoint(x: f0.midX, y: f0.midY)
        let p0VP = CGPoint(x: p0.x, y: p0.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(atContentPoint: p0, viewportPoint: p0VP)
        // Drive viewportPoint.x past right edge with fallback contentPoint stuck in column 0:
        // X-clamping must convert (bounds.width - 1, p0VP.y) and select through s0-2.
        let pastRightVP = CGPoint(x: collectionView.bounds.width + 80, y: p0VP.y)
        driver.updateSlideSelection(atContentPoint: p0, viewportPoint: pastRightVP)
        XCTAssertEqual(controller.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"], "out-of-bounds X viewport point must clamp to right edge")
        driver.endSlideSelection()

        // `.began` with currentViewportPoint over the bottom 76pt bar and currentContentPoint
        // pointing at an obscured tile below visibleMaxY must clamp instead of selecting it.
        cleanInputs.selectedPhotoIDs = []
        controller.update(cleanInputs)
        let visibleMaxY: CGFloat = collectionView.bounds.height - insets.bottom
        var obscuredItemIndex: Int?
        for idx in 0..<60 {
            let f: CGRect = controller.layout.geometry.itemFrame(section: 0, item: idx)
            let vpMinY: CGFloat = f.minY - collectionView.contentOffset.y
            if vpMinY > visibleMaxY + 10 {
                obscuredItemIndex = idx
                break
            }
        }
        let obscuredIdx: Int = try XCTUnwrap(obscuredItemIndex, "expected a tile obscured underneath the bottom bar")
        let obscuredFrame: CGRect = controller.layout.geometry.itemFrame(section: 0, item: obscuredIdx)
        let obscuredContent = CGPoint(x: obscuredFrame.midX, y: obscuredFrame.midY)
        let obscuredVP = CGPoint(x: obscuredContent.x, y: obscuredContent.y - collectionView.contentOffset.y)
        driver.beginSlideSelection(
            atContentPoint: p0,
            viewportPoint: p0VP,
            currentContentPoint: obscuredContent,
            currentViewportPoint: obscuredVP
        )
        XCTAssertFalse(
            controller.selectedPhotoIDs.contains("s0-\(obscuredIdx)"),
            "beginSlideSelection must clamp currentContentPoint so tiles under the bottom bar are never selected"
        )
        driver.endSlideSelection()

        // 4. Multi-section grid: inter-section header must NOT snap to first/last,
        //    while top section-0 header and bottom last-section padding still snap cleanly.
        let multi = try makeGrid(sectionSizes: [6, 6], tier: .threeColumns)
        var multiInputs = try XCTUnwrap(multi.inputs)
        multiInputs.isSelecting = true
        multi.update(multiInputs)
        multi.collectionView.layoutIfNeeded()
        let multiDriver: MomentsGridSelectionDriver = multi.selectionDriver
        let multiOffset: CGPoint = multi.collectionView.contentOffset

        let ms02: CGRect = multi.layout.geometry.itemFrame(section: 0, item: 2)
        let ms04: CGRect = multi.layout.geometry.itemFrame(section: 0, item: 4)
        let p02 = CGPoint(x: ms02.midX, y: ms02.midY)
        let p04 = CGPoint(x: ms04.midX, y: ms04.midY)
        multiDriver.beginSlideSelection(atContentPoint: p02, viewportPoint: CGPoint(x: p02.x, y: p02.y - multiOffset.y))
        multiDriver.updateSlideSelection(atContentPoint: p04, viewportPoint: CGPoint(x: p04.x, y: p04.y - multiOffset.y))
        XCTAssertEqual(multi.selectedPhotoIDs, ["s0-2", "s0-3", "s0-4"])

        // Sweep directly onto section 1's inter-section header: selection must hold steady.
        let s1Header: CGRect = multi.layout.geometry.headerFrame(section: 1)
        XCTAssertGreaterThan(s1Header.height, 0, "section 1 header must have positive height")
        let headerMid = CGPoint(x: s1Header.midX, y: s1Header.midY)
        multiDriver.updateSlideSelection(
            atContentPoint: headerMid,
            viewportPoint: CGPoint(x: headerMid.x, y: headerMid.y - multiOffset.y)
        )
        XCTAssertEqual(multi.selectedPhotoIDs, ["s0-2", "s0-3", "s0-4"], "inter-section header must never snap to first/last photo")

        // Above section 0's grid snaps to s0-0.
        let aboveFirst = CGPoint(x: p02.x, y: 1)
        multiDriver.updateSlideSelection(
            atContentPoint: aboveFirst,
            viewportPoint: CGPoint(x: aboveFirst.x, y: max(multi.collectionView.adjustedContentInset.top + 1, aboveFirst.y - multiOffset.y))
        )
        // Drive directly with contentPoint above gridTop(0) via visible viewport point when contentOffset is at top.
        XCTAssertEqual(multi.selectedPhotoIDs, ["s0-0", "s0-1", "s0-2"], "sweeping above section 0 must snap to first photo")

        // Below section 1's last row snaps to s1-5 (s0-2..s0-5 + s1-0..s1-5 = 10 photos).
        let belowLast = CGPoint(x: p02.x, y: multi.collectionView.contentSize.height - 1)
        multiDriver.updateSlideSelection(
            atContentPoint: belowLast,
            viewportPoint: CGPoint(x: belowLast.x, y: belowLast.y - multiOffset.y)
        )
        XCTAssertTrue(multi.selectedPhotoIDs.contains("s1-5"), "sweeping below last section must snap to last photo")
        XCTAssertEqual(multi.selectedPhotoIDs.count, 10)
        multiDriver.endSlideSelection()

        // 5. Unanchored drag (started on empty header padding) cancels cleanly if grid becomes empty.
        multiDriver.beginSlideSelection(atContentPoint: CGPoint(x: 40, y: 2), viewportPoint: CGPoint(x: 40, y: 2))
        XCTAssertTrue(multiDriver.isDragging)
        multiInputs.sections = []
        multiInputs.sectionsVersion += 1
        multi.update(multiInputs)
        XCTAssertFalse(multiDriver.isDragging, "emptying grid during unanchored drag must cancel active drag")
    }

    /// M8 regression: batch share exports JPEG files on disk one-by-one and
    /// immediately aborts and removes its staging folder when cancelled.
    func testShareExporterStreamsJPEGFilesAndCleansUpOnCancel() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48))
        let syntheticImage: UIImage = renderer.image { ctx in
            UIColor.systemBrown.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        }

        // 1. Successful file-backed export.
        let exportDir: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-share-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: exportDir) }

        let urls: [URL] = await MomentsShareExporter.exportFiles(
            photoIDs: ["p1", "p2", "p3"],
            directory: exportDir,
            isStillActive: { true },
            loadImage: { _ in syntheticImage }
        )
        XCTAssertEqual(urls.count, 3)
        for url in urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let data = try Data(contentsOf: url)
            XCTAssertNotNil(UIImage(data: data))
        }

        // 2. Cancelling mid-export stops loading remaining photos and deletes temp directory.
        let cancelDir: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-share-cancel-\(UUID().uuidString)", isDirectory: true)
        var stillSelecting = true
        var loadedCount = 0
        let cancelledURLs: [URL] = await MomentsShareExporter.exportFiles(
            photoIDs: (0..<20).map { "p\($0)" },
            directory: cancelDir,
            isStillActive: { stillSelecting },
            loadImage: { _ in
                loadedCount += 1
                if loadedCount == 2 {
                    stillSelecting = false
                }
                return syntheticImage
            }
        )
        XCTAssertTrue(cancelledURLs.isEmpty)
        XCTAssertEqual(loadedCount, 2, "must stop decoding as soon as selection exits")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelDir.path), "staging directory must be deleted on cancel")
    }

    func testZoomSourceViewFindsOnScreenTileWithoutScrollingScrollsOffScreenPhotoNAndRestoresHiddenCells() throws {
        let controller: MomentsGridController = try makeGrid(sectionSizes: [120, 120], tier: .threeColumns)
        let registry = PhonePhotoZoomSourceRegistry()
        registry.momentsGrid = controller

        // 1. On-screen tile: returns its tile view with matching continuous corner radius and zero scroll shift.
        let initialOffsetY: CGFloat = controller.collectionView.contentOffset.y
        let onScreenView = try XCTUnwrap(controller.zoomSourceView(for: "s0-1", initialPhotoID: "s0-1"))
        XCTAssertEqual(controller.collectionView.contentOffset.y, initialOffsetY, accuracy: 0.5)
        XCTAssertEqual(onScreenView.layer.cornerRadius, PhoneRadius.thumbnail, accuracy: 0.1)
        XCTAssertFalse(onScreenView.isHidden)
        XCTAssertEqual(onScreenView.alpha, 1.0, accuracy: 0.001)

        // 2. Paged to off-screen photo N far down in section 1: scrolls synchronously to materialize tile N.
        let targetID = "s1-42"
        let targetIndexPath = try XCTUnwrap(controller.indexPath(forPhotoID: targetID))
        XCTAssertNil(controller.collectionView.cellForItem(at: targetIndexPath), "target cell should start off-screen")

        let offScreenView = try XCTUnwrap(controller.zoomSourceView(for: targetID, initialPhotoID: "s0-1"))
        XCTAssertGreaterThan(controller.collectionView.contentOffset.y, initialOffsetY + 200, "grid must scroll to bring off-screen photo N into view")
        let materializedCell = try XCTUnwrap(controller.collectionView.cellForItem(at: targetIndexPath) as? MomentsPhotoCell)
        XCTAssertTrue(offScreenView === materializedCell.tile)
        XCTAssertFalse(materializedCell.isHidden)
        XCTAssertFalse(materializedCell.tile.isHidden)

        // 3. iOS 26 interrupted zoom hardening: restoreVisibleZoomSourceCells unhides any hidden cell/tile.
        materializedCell.isHidden = true
        materializedCell.alpha = 0
        materializedCell.tile.isHidden = true
        materializedCell.tile.alpha = 0
        controller.restoreVisibleZoomSourceCells()
        XCTAssertFalse(materializedCell.isHidden)
        XCTAssertEqual(materializedCell.alpha, 1.0, accuracy: 0.001)
        XCTAssertFalse(materializedCell.tile.isHidden)
        XCTAssertEqual(materializedCell.tile.alpha, 1.0, accuracy: 0.001)

        // 4. `prepareForReuse()` also clears any hidden/transparent tile state.
        materializedCell.isHidden = true
        materializedCell.alpha = 0
        materializedCell.tile.isHidden = true
        materializedCell.tile.alpha = 0
        materializedCell.prepareForReuse()
        XCTAssertFalse(materializedCell.isHidden)
        XCTAssertEqual(materializedCell.alpha, 1.0, accuracy: 0.001)
        XCTAssertFalse(materializedCell.tile.isHidden)
        XCTAssertEqual(materializedCell.tile.alpha, 1.0, accuracy: 0.001)

        // 5. Active grid pinch returns nil so zoom never steals a cell mid-pinch.
        let targetFrame: CGRect = controller.layout.geometry.itemFrame(section: targetIndexPath.section, item: targetIndexPath.item)
        let contentPoint = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let fingers = CGPoint(
            x: contentPoint.x - controller.collectionView.contentOffset.x,
            y: contentPoint.y - controller.collectionView.contentOffset.y
        )
        controller.pinch.pinchBegan(at: contentPoint, fingers: fingers)
        XCTAssertTrue(controller.pinch.isActive)
        XCTAssertNil(controller.zoomSourceView(for: targetID, initialPhotoID: "s0-1"))
        controller.pinch.pinchEnded(velocity: 0)
        XCTAssertFalse(controller.pinch.isActive)

        // 6. Off-window grid returns nil instead of handing UIKit a detached cell.
        windows.last?.rootViewController = nil
        XCTAssertNil(controller.collectionView.window)
        XCTAssertNil(controller.zoomSourceView(for: targetID, initialPhotoID: "s0-1"))
    }

    func testZoomHostingControllerConfiguresNativeZoomTransitionAndSessionState() {
        let registry = PhonePhotoZoomSourceRegistry()
        let session = PhonePhotoZoomSession(initialPhotoID: "D0030", usesSystemZoom: true)
        let controller = PhonePhotoZoomHostingController(
            rootView: AnyView(Color.clear),
            session: session,
            registry: registry,
            freezeToken: nil,
            reduceMotionEnabled: false
        )
        XCTAssertEqual(controller.modalPresentationStyle, .fullScreen)
        XCTAssertTrue(controller.modalPresentationCapturesStatusBarAppearance)
        XCTAssertTrue(session.usesSystemZoom)
        XCTAssertFalse(controller.usesReducedMotionCrossDissolve)
        XCTAssertNotNil(controller.preferredTransition, "zoom hosting controller must configure system .zoom preferredTransition")
        XCTAssertEqual(session.initialPhotoID, "D0030")
        XCTAssertEqual(session.activePhotoID, "D0030")
        XCTAssertEqual(session.backdropOpacity, 0.0, accuracy: 0.001)

        let reducedSession = PhonePhotoZoomSession(initialPhotoID: "D0030", usesSystemZoom: false)
        let reducedController = PhonePhotoZoomHostingController(
            rootView: AnyView(Color.clear),
            session: reducedSession,
            registry: registry,
            freezeToken: nil,
            reduceMotionEnabled: true
        )
        XCTAssertFalse(reducedSession.usesSystemZoom)
        XCTAssertTrue(reducedController.usesReducedMotionCrossDissolve)
        XCTAssertEqual(reducedController.modalTransitionStyle, .crossDissolve)
        XCTAssertNotNil(reducedController.preferredTransition)
        XCTAssertEqual(reducedSession.backdropOpacity, 1.0, accuracy: 0.001)

        // Rapid taps from the Moments root overwrite the single root photo route
        // rather than appending `[.photo(A), .photo(B)]` onto the NavigationStack.
        let router = PhoneRouter()
        MomentsGridProjection.openPhoto("D0030", on: router)
        XCTAssertEqual(router.momentsPath, [.photo("D0030", memoryID: nil)])
        MomentsGridProjection.openPhoto("D0031", on: router)
        XCTAssertEqual(router.momentsPath, [.photo("D0031", memoryID: nil)])

        // DisplayLink session uses a weak proxy target and deallocates cleanly.
        weak var weakLinkSession: PhoneZoomDisplayLinkSession?
        do {
            let linkSession = PhoneZoomDisplayLinkSession(onTick: {})
            weakLinkSession = linkSession
            XCTAssertTrue(linkSession.isActive)
        }
        XCTAssertNil(weakLinkSession, "PhoneZoomDisplayLinkSession must not retain itself through CADisplayLink")
    }

    func testReduceMotionFallbackDismissGuardReusesTouchCounterAndBlocksPinchAndMultiTouch() throws {
        let registry = PhonePhotoZoomSourceRegistry()
        let session = PhonePhotoZoomSession(initialPhotoID: "D0030", usesSystemZoom: false)
        let controller = PhonePhotoZoomHostingController(
            rootView: AnyView(Color.clear),
            session: session,
            registry: registry,
            freezeToken: nil,
            reduceMotionEnabled: true
        )
        controller.loadViewIfNeeded()

        XCTAssertTrue(controller.usesReducedMotionCrossDissolve)
        XCTAssertFalse(session.usesSystemZoom)
        XCTAssertEqual(session.hasMultipleTouchesProvider?(), false)
        XCTAssertEqual(session.hasPresentedViewControllerProvider?(), false)

        // Two-finger pinch sets both `hasMultipleTouches` and `hadMultipleTouchesInCurrentSequence`,
        // and keeps blocking fallback dismissal even if one finger lifts a frame before the other.
        let touch1 = UITouch()
        let touch2 = UITouch()
        let event = UIEvent()
        controller.touchCounter.touchesBegan([touch1], with: event)
        XCTAssertFalse(controller.touchCounter.hasMultipleTouches)
        XCTAssertFalse(controller.touchCounter.hadMultipleTouchesInCurrentSequence)
        XCTAssertEqual(session.hasMultipleTouchesProvider?(), false)

        controller.touchCounter.touchesBegan([touch2], with: event)
        XCTAssertTrue(controller.touchCounter.hasMultipleTouches)
        XCTAssertTrue(controller.touchCounter.hadMultipleTouchesInCurrentSequence)
        XCTAssertEqual(session.hasMultipleTouchesProvider?(), true)

        controller.touchCounter.touchesEnded([touch2], with: event)
        XCTAssertFalse(controller.touchCounter.hasMultipleTouches)
        XCTAssertTrue(controller.touchCounter.hadMultipleTouchesInCurrentSequence)
        XCTAssertEqual(
            session.hasMultipleTouchesProvider?(),
            true,
            "lifting one finger of a pinch early must keep blocking fallback pull-down until all fingers lift"
        )

        controller.touchCounter.touchesEnded([touch1], with: event)
        XCTAssertFalse(controller.touchCounter.hasMultipleTouches)
        XCTAssertFalse(controller.touchCounter.hadMultipleTouchesInCurrentSequence)
        XCTAssertEqual(session.hasMultipleTouchesProvider?(), false)

        // PhotoDismissPanGesture.Coordinator rejects multi-touch pans directly and
        // delegates single-finger drags through PhotoZoomDismissPolicy.shouldBeginFallbackPan.
        var isPinching = false
        var isZoomed = false
        var isEditorFocused = false
        let coordinator = PhotoDismissPanGesture.Coordinator { start, translation, velocity, touchCount, hasActiveTextInput in
            PhotoZoomDismissPolicy.shouldBeginFallbackPan(
                touchCount: touchCount,
                hasMultipleTouches: session.hasMultipleTouchesProvider?() ?? false,
                isZoomed: isZoomed,
                isPinching: isPinching,
                isEditorFocused: isEditorFocused || hasActiveTextInput,
                hasPresentedSheet: session.hasPresentedViewControllerProvider?() ?? false,
                startX: Double(start.x),
                viewportWidth: 402,
                translationX: Double(translation.width),
                translationY: Double(translation.height),
                velocityX: Double(velocity.width),
                velocityY: Double(velocity.height),
                isRightToLeft: false
            )
        }

        let pan = SyntheticPhotoDismissPanRecognizer()
        pan.syntheticLocation = CGPoint(x: 200, y: 360)
        pan.syntheticTranslation = CGPoint(x: 4, y: 28)

        pan.syntheticTouchCount = 2
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "two-finger pinch must never begin fallback pull-down")

        pan.syntheticTouchCount = 0
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "zero-touch pan must never begin fallback pull-down")

        pan.syntheticTouchCount = 1
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(pan), "single-finger downward pull at rest must begin")

        // A very slow pull: UIKit's translation is still under a point.
        pan.syntheticTranslation = CGPoint(x: 0, y: 0.67)
        pan.syntheticVelocity = CGPoint(x: 0, y: 60)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(pan), "a very slow downward pull must begin")
        pan.syntheticVelocity = CGPoint(x: 60, y: 0)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "a very slow sideways drag belongs to the pager")
        pan.syntheticTranslation = CGPoint(x: 4, y: 28)
        pan.syntheticVelocity = .zero

        isPinching = true
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "active pinch/rubber-band must block fallback pull-down")
        isPinching = false

        isZoomed = true
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "zoomed photo must block fallback pull-down")
        isZoomed = false

        isEditorFocused = true
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "focused keyboard must block fallback pull-down")
        isEditorFocused = false

        // Touch counter multi-touch sequence blocks even when pan reports 1 remaining finger.
        controller.touchCounter.touchesBegan([touch1, touch2], with: event)
        controller.touchCounter.touchesEnded([touch2], with: event)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan), "touch counter multi-touch sequence must block remaining single touch")
        controller.touchCounter.touchesEnded([touch1], with: event)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(pan), "next single-finger pull-down works after all fingers lift")

        // Reduce-motion `.crossDissolve` dismiss reveals an off-screen paged-to photo N in the Moments grid.
        let gridController = try makeGrid(sectionSizes: [40, 60], tier: .threeColumns, reduceMotion: true)
        let gridRegistry = PhonePhotoZoomSourceRegistry()
        gridRegistry.momentsGrid = gridController
        let initialOffsetY: CGFloat = gridController.collectionView.contentOffset.y
        let pagedSession = PhonePhotoZoomSession(initialPhotoID: "s0-1", usesSystemZoom: false)
        let pagedHost = PhonePhotoZoomHostingController(
            rootView: AnyView(Color.clear),
            session: pagedSession,
            registry: gridRegistry,
            freezeToken: nil,
            reduceMotionEnabled: true
        )
        gridController.present(pagedHost, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        pagedSession.activePhotoID = "s1-42"
        gridController.dismiss(animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(
            gridController.collectionView.contentOffset.y,
            initialOffsetY + 200,
            "dismissing Reduce Motion cross-dissolve after paging to photo N must reveal photo N in the Moments grid"
        )
    }

    func testFallbackDismissKeyboardGuardAppliesOnlyToMomentsModalRoute() throws {
        XCTAssertTrue(
            WritingPage.blocksKeyboardDismissOnFallbackPan(hasZoomSession: true),
            "Moments modal route (zoomSession != nil) must guard pull-down dismissal while keyboard is focused"
        )
        XCTAssertFalse(
            WritingPage.blocksKeyboardDismissOnFallbackPan(hasZoomSession: false),
            "NavigationStack route (zoomSession == nil) must keep pull-down auto-save while typing"
        )

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let rootVC = UIViewController()
        let textView = UITextView(frame: CGRect(x: 16, y: 200, width: 320, height: 80))
        rootVC.view.addSubview(textView)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        windows.append(window)

        textView.becomeFirstResponder()
        defer { textView.resignFirstResponder() }
        XCTAssertTrue(
            PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: window),
            "test fixture must have an active UIKit text-input first responder"
        )

        var isPinching = false
        func makeCoordinator(hasZoomSession: Bool, isEditorFocused: Bool) -> PhotoDismissPanGesture.Coordinator {
            let blocksKeyboard: Bool = WritingPage.blocksKeyboardDismissOnFallbackPan(hasZoomSession: hasZoomSession)
            return PhotoDismissPanGesture.Coordinator { start, translation, velocity, touchCount, hasActiveTextInput in
                PhotoZoomDismissPolicy.shouldBeginFallbackPan(
                    touchCount: touchCount,
                    hasMultipleTouches: false,
                    isZoomed: false,
                    isPinching: isPinching,
                    isEditorFocused: isEditorFocused || hasActiveTextInput,
                    blocksWhenEditorFocused: blocksKeyboard,
                    hasPresentedSheet: false,
                    startX: Double(start.x),
                    viewportWidth: 402,
                    translationX: Double(translation.width),
                    translationY: Double(translation.height),
                    velocityX: Double(velocity.width),
                    velocityY: Double(velocity.height),
                    isRightToLeft: false
                )
            }
        }

        let pan = SyntheticPhotoDismissPanRecognizer()
        pan.syntheticTouchCount = 1
        pan.syntheticLocation = CGPoint(x: 200, y: 360)
        pan.syntheticTranslation = CGPoint(x: 0, y: 32)
        rootVC.view.addGestureRecognizer(pan)

        // Moments modal route (`zoomSession != nil`): blocked by active keyboard/editor focus.
        let modalCoordinator = makeCoordinator(hasZoomSession: true, isEditorFocused: true)
        XCTAssertFalse(
            modalCoordinator.gestureRecognizerShouldBegin(pan),
            "Moments modal route must block pull-down dismissal when keyboard is focused"
        )
        let modalFirstResponderOnly = makeCoordinator(hasZoomSession: true, isEditorFocused: false)
        XCTAssertFalse(
            modalFirstResponderOnly.gestureRecognizerShouldBegin(pan),
            "Moments modal route must also block via live UIKit text-input first responder"
        )

        // NavigationStack route (`zoomSession == nil`): allowed while typing, still guarded against pinch & multi-touch.
        let navStackCoordinator = makeCoordinator(hasZoomSession: false, isEditorFocused: true)
        XCTAssertTrue(
            navStackCoordinator.gestureRecognizerShouldBegin(pan),
            "NavigationStack route must allow single-finger pull-down dismissal while typing"
        )
        isPinching = true
        XCTAssertFalse(
            navStackCoordinator.gestureRecognizerShouldBegin(pan),
            "NavigationStack route must still block pull-down dismissal during an active pinch"
        )
        isPinching = false
        pan.syntheticTouchCount = 2
        XCTAssertFalse(
            navStackCoordinator.gestureRecognizerShouldBegin(pan),
            "NavigationStack route must still block multi-touch pull-down dismissal"
        )
    }

    func testZoomSourceViewResolvesFoldedDuplicateIDToPrimaryCell() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        Self.containers.append(container)
        let context = container.mainContext
        let baseDate = Date(timeIntervalSince1970: 1_781_517_600.625)
        let trip = Trip(id: "dup-trip", name: "Dup Trip")
        let primary = MediaItem(
            id: "own-primary",
            captureDate: baseDate,
            latitude: 38.7139,
            longitude: -9.1394,
            kind: .photo,
            width: 4032,
            height: 3024,
            tripID: trip.id,
            trip: trip,
            duration: nil,
            perceptualHash: "aabbccddeeff0011"
        )
        primary.sourceRaw = MediaSource.photos.rawValue
        primary.ownerAccountID = MomentsAccount.localID
        let folded = MediaItem(
            id: "partner-dup",
            captureDate: baseDate.addingTimeInterval(0.03),
            latitude: 38.71392,
            longitude: -9.1394,
            kind: .photo,
            width: 2048,
            height: 1536,
            tripID: trip.id,
            trip: trip,
            duration: nil,
            perceptualHash: nil
        )
        folded.sourceRaw = SyncModelCoding.sharedSourceRaw
        folded.ownerAccountID = "partner-1"
        context.insert(trip)
        context.insert(primary)
        context.insert(folded)
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let shelf = ChapterShelf(store: store)
        for _ in 0..<80 {
            if await shelf.refresh(), shelf.isBuilt { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(shelf.primaryPhotoID(for: "partner-dup"), "own-primary")

        let controller = MomentsGridController()
        let section = MomentsGridSection(
            id: "dup-trip",
            chapterID: "dup-trip",
            title: "Dup Trip",
            startDate: baseDate,
            endDate: baseDate,
            isShared: false,
            photos: [
                MomentsPhotoEntry(
                    id: "own-primary",
                    chapterID: "dup-trip",
                    chapterName: "Dup Trip",
                    title: "",
                    date: baseDate,
                    isVideo: false,
                    isFavorite: false,
                    writers: nil,
                    placeNames: [],
                    memoryTexts: [],
                    commentTexts: []
                )
            ]
        )
        controller.update(MomentsGridController.Inputs(
            sections: [section],
            sectionsVersion: 1,
            tier: .threeColumns,
            header: AnyView(Text(verbatim: "Moments")),
            headerKey: 1,
            isPinchEnabled: true,
            reduceMotion: true,
            locale: Locale(identifier: "en_US"),
            calendar: Calendar(identifier: .gregorian),
            thumbnails: try makeThumbnails(),
            actions: nil,
            shelf: shelf,
            router: nil,
            tabBar: nil,
            onTierChange: { _, _ in }
        ))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        controller.view.layoutIfNeeded()
        controller.collectionView.layoutIfNeeded()

        let resolvedTile = try XCTUnwrap(controller.zoomSourceView(for: "partner-dup", initialPhotoID: "own-primary"))
        let cell = try XCTUnwrap(controller.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MomentsPhotoCell)
        XCTAssertTrue(resolvedTile === cell.tile)
    }

    func testUnloadedTileBreathesAtCalmTempoAndStopsUnderReduceMotion() throws {
        let normal = try makeGrid(sectionSizes: [3], tier: .threeColumns, reduceMotion: false)
        let firstCell = try XCTUnwrap(normal.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MomentsPhotoCell)
        let breath = try XCTUnwrap(firstCell.tile.breathingAnimation as? CABasicAnimation)
        XCTAssertEqual(breath.duration, MotionTiming.breath, accuracy: 1e-6)
        XCTAssertTrue(breath.autoreverses)

        var reducedInputs = try XCTUnwrap(normal.inputs)
        reducedInputs.reduceMotion = true
        normal.update(reducedInputs)
        XCTAssertNil(firstCell.tile.breathingAnimation, "turning Reduce Motion on must stop breathing immediately")

        let reduced = try makeGrid(sectionSizes: [3], tier: .threeColumns, reduceMotion: true)
        let reducedCell = try XCTUnwrap(reduced.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MomentsPhotoCell)
        XCTAssertNil(reducedCell.tile.breathingAnimation, "unloaded tiles must not breathe when Reduce Motion is on")
    }

    /// With Reduce Motion on (P1-3): pinching never activates the scaling
    /// canvas or shifts the grid (zero white margins / ghosting), and switching
    /// tier (via pinch or 9 → 5 tap) cross-dissolves the collection view in
    /// place over `MotionTiming.fadeIn` while keeping the anchor photo steady.
    func testReduceMotionPinchAndNineColumnTapSkipScalingCanvasAndCrossDissolveInPlace() throws {
        var changes: [(MomentsGridZoomTier, MomentsGridZoomTier)] = []
        let controller = try makeGrid(sectionSizes: [120, 120], tier: .threeColumns, reduceMotion: true) { next, old in
            changes.append((next, old))
        }
        let collectionView: UICollectionView = controller.collectionView
        let photoFrame: CGRect = controller.layout.geometry.itemFrame(section: 0, item: 31)
        collectionView.setContentOffset(
            CGPoint(x: 0, y: photoFrame.midY - collectionView.bounds.height * 0.45),
            animated: false
        )
        collectionView.layoutIfNeeded()
        let contentPoint = CGPoint(x: photoFrame.midX, y: photoFrame.midY)
        let fingers = CGPoint(
            x: contentPoint.x - collectionView.contentOffset.x,
            y: contentPoint.y - collectionView.contentOffset.y
        )
        let anchor = try XCTUnwrap(controller.layout.geometry.anchor(at: contentPoint))
        let driver: MomentsGridPinchDriver = controller.pinch

        // 1. Small pinch that stays on the same tier: no canvas, no transform, no transition.
        collectionView.layer.removeAllAnimations()
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        XCTAssertTrue(driver.isActive)
        XCTAssertFalse(driver.acceptsTaps)
        XCTAssertTrue(driver.canvas.isHidden, "Reduce Motion must never show the scaling pinch canvas")
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty)
        XCTAssertEqual(collectionView.transform, .identity)

        driver.pinchChanged(scale: 0.96, fingers: fingers)
        XCTAssertTrue(driver.canvas.isHidden)
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty)
        XCTAssertEqual(collectionView.transform, .identity)

        driver.pinchEnded(velocity: 0)
        XCTAssertFalse(driver.isActive)
        XCTAssertEqual(controller.tier, .threeColumns)
        XCTAssertNil(collectionView.layer.animation(forKey: "transition"), "unchanged tier should not crossfade")
        XCTAssertTrue(changes.isEmpty)

        // 2. Pinch 3 -> 5: stays full-width with no scaling canvas mid-gesture, then cross-dissolves in place.
        driver.pinchBegan(at: contentPoint, fingers: fingers)
        driver.pinchChanged(scale: 0.8, fingers: fingers)
        XCTAssertTrue(driver.canvas.isHidden, "mid-pinch under Reduce Motion must not show scaling canvas")
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty)
        XCTAssertEqual(collectionView.transform, .identity)
        XCTAssertEqual(collectionView.frame.width, 402, accuracy: 0.1)

        driver.pinchChanged(scale: 0.62, fingers: fingers)
        driver.pinchEnded(velocity: 0)
        XCTAssertFalse(driver.isActive)
        XCTAssertTrue(driver.canvas.isHidden)
        XCTAssertTrue(driver.canvas.shownLayers.isEmpty)
        XCTAssertEqual(collectionView.transform, .identity)
        XCTAssertEqual(controller.tier, .fiveColumns)
        XCTAssertEqual(changes.map(\.0), [.fiveColumns])
        let settledY: CGFloat = controller.layout.geometry.point(of: anchor).y - collectionView.contentOffset.y
        XCTAssertEqual(settledY, fingers.y, accuracy: 1.0, "anchor photo must stay at fingers.y after cross-dissolve")

        let pinchTransition = try XCTUnwrap(
            collectionView.layer.animation(forKey: "transition") as? CATransition,
            "tier switch under Reduce Motion must cross-dissolve in place"
        )
        XCTAssertEqual(pinchTransition.type, .fade)
        XCTAssertEqual(pinchTransition.duration, MotionTiming.fadeIn, accuracy: 0.01)

        // 3. 9 -> 5 tap under Reduce Motion also skips scaling canvas and cross-dissolves in place.
        let nineController = try makeGrid(sectionSizes: [90], tier: .nineColumns, reduceMotion: true)
        nineController.collectionView.layer.removeAllAnimations()
        nineController.collectionView(nineController.collectionView, didSelectItemAt: IndexPath(item: 18, section: 0))
        XCTAssertEqual(nineController.tier, .fiveColumns)
        XCTAssertTrue(nineController.pinch.canvas.isHidden)
        XCTAssertTrue(nineController.pinch.canvas.shownLayers.isEmpty)
        let tapTransition = try XCTUnwrap(
            nineController.collectionView.layer.animation(forKey: "transition") as? CATransition,
            "9 -> 5 tap under Reduce Motion must cross-dissolve in place"
        )
        XCTAssertEqual(tapTransition.type, .fade)
        XCTAssertEqual(tapTransition.duration, MotionTiming.fadeIn, accuracy: 0.01)

        // 4. Toggling Reduce Motion live (false -> true -> false) on the same
        // controller switches immediately between scaling canvas and cross-dissolve.
        let live = try makeGrid(sectionSizes: [120], tier: .threeColumns, reduceMotion: false)
        let liveCV: UICollectionView = live.collectionView
        let liveFrame: CGRect = live.layout.geometry.itemFrame(section: 0, item: 10)
        let liveContent = CGPoint(x: liveFrame.midX, y: liveFrame.midY)
        let liveFingers = CGPoint(
            x: liveContent.x - liveCV.contentOffset.x,
            y: liveContent.y - liveCV.contentOffset.y
        )

        // Normal -> canvas active
        live.pinch.pinchBegan(at: liveContent, fingers: liveFingers)
        live.pinch.pinchChanged(scale: 0.8, fingers: liveFingers)
        XCTAssertFalse(live.pinch.canvas.isHidden, "normal motion must use the scaling pinch canvas")
        live.pinch.pinchEnded(velocity: 0)
        let settle1 = Date().addingTimeInterval(3)
        while live.pinch.isActive, Date() < settle1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        // Toggle Reduce Motion ON -> canvas stays hidden, cross-dissolves in place
        var updatedInputs = try XCTUnwrap(live.inputs)
        updatedInputs.reduceMotion = true
        live.update(updatedInputs)
        liveCV.layer.removeAllAnimations()
        live.pinch.pinchBegan(at: liveContent, fingers: liveFingers)
        live.pinch.pinchChanged(scale: 0.62, fingers: liveFingers)
        XCTAssertTrue(live.pinch.canvas.isHidden, "turning Reduce Motion on must skip the scaling canvas immediately")
        live.pinch.pinchEnded(velocity: 0)
        XCTAssertNotNil(liveCV.layer.animation(forKey: "transition") as? CATransition)

        // Toggle Reduce Motion OFF -> canvas active again
        updatedInputs.reduceMotion = false
        live.update(updatedInputs)
        live.pinch.pinchBegan(at: liveContent, fingers: liveFingers)
        live.pinch.pinchChanged(scale: 1.4, fingers: liveFingers)
        XCTAssertFalse(live.pinch.canvas.isHidden, "turning Reduce Motion off must restore the scaling canvas immediately")
        live.pinch.pinchEnded(velocity: 0)
        let settle2 = Date().addingTimeInterval(3)
        while live.pinch.isActive, Date() < settle2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// P2-3, P2-8 & P3: Reduce Motion keeps opacity crossfades (never `nil` instant pop)
    /// for the Moments selection bar and WritingPage single-tap chrome toggle,
    /// and clearing search via `MomentsAsyncProjectionController` cancels any
    /// pending debounce and restores full-library state immediately.
    func testReduceMotionSelectionBarWritingChromeAndProjectionSearchClear() async throws {
        XCTAssertEqual(MomentsPage.selectionTransitionAnimation(entering: true, reduceMotion: true), Motion.fadeIn)
        XCTAssertEqual(MomentsPage.selectionTransitionAnimation(entering: false, reduceMotion: true), Motion.fadeOut)
        XCTAssertEqual(MomentsPage.selectionTransitionAnimation(entering: true, reduceMotion: false), Motion.quick)
        XCTAssertEqual(MomentsPage.selectionTransitionAnimation(entering: false, reduceMotion: false), Motion.quick)
        XCTAssertEqual(WritingPage.chromeToggleAnimation(hiding: true), Motion.fadeOut)
        XCTAssertEqual(WritingPage.chromeToggleAnimation(hiding: false), Motion.fadeIn)

        // Real projection debounce cancel & synchronous reset when entering selection mode.
        let projection = MomentsAsyncProjectionController()
        projection.updateSearchText("journeyC", delay: .milliseconds(40))
        projection.updateSearchText("")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(projection.debouncedSearchText, "", "clearing search must cancel any pending debounce task")

        projection.updateSearchText("journeyC", delay: .milliseconds(20))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(projection.debouncedSearchText, "journeyC")
        projection.updateSearchText("")
        XCTAssertEqual(projection.debouncedSearchText, "", "clearing a committed search must apply synchronously")
    }

    /// Option B (aligned with Apple Photos): entering selection mode while typing
    /// commits any pending debounced query immediately without clearing it, and
    /// trims whitespace-only queries to empty.
    func testCommitSearchTextImmediatelyPreservesActiveQueryAndCancelsPendingDebounce() async throws {
        let projection = MomentsAsyncProjectionController()
        projection.updateSearchText("journeyC", delay: .milliseconds(80))
        XCTAssertEqual(projection.debouncedSearchText, "", "debounce window should not have fired yet")

        projection.commitSearchTextImmediately("journeyC")
        XCTAssertEqual(projection.debouncedSearchText, "journeyC", "entering selection mode must commit pending search immediately")

        // Ensure no stale debounce task overwrites the committed query later.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(projection.debouncedSearchText, "journeyC")

        // Calling again with the same query keeps it intact (no spurious clear).
        projection.commitSearchTextImmediately("journeyC")
        XCTAssertEqual(projection.debouncedSearchText, "journeyC")

        // Whitespace-only text normalizes to empty synchronously.
        projection.commitSearchTextImmediately("   \n ")
        XCTAssertEqual(projection.debouncedSearchText, "")
    }

    func testTileCreatesOverlaysOnDemandAndReusesThemInStackingOrder() throws {
        let tile = MomentsPhotoTileView(frame: CGRect(x: 0, y: 0, width: 124, height: 124))
        let thumbnails = try makeThumbnails()
        let plain = makeSection(id: "plain", count: 1).photos[0]
        let marked = MomentsPhotoEntry(
            id: "marked", chapterID: "c", chapterName: "Trip", title: "", date: nil,
            isVideo: true, isFavorite: true, writers: .me, placeNames: [], memoryTexts: [], commentTexts: []
        )
        func configure(_ photo: MomentsPhotoEntry, tier: MomentsGridZoomTier) {
            tile.configure(photo: photo, tier: tier, thumbnails: thumbnails, actions: nil,
                           displayScale: 3, reduceMotion: true)
            tile.layoutIfNeeded()
        }
        configure(plain, tier: .threeColumns)
        let surface = try XCTUnwrap(tile.subviews.first)
        XCTAssertEqual(tile.subviews.count, 1)
        XCTAssertEqual(surface.subviews.count, 1)
        tile.setSelectionState(isSelecting: true, isSelected: true)
        tile.layoutIfNeeded()
        let check = try XCTUnwrap(tile.subviews.last as? MomentsSelectionBadgeView)
        XCTAssertEqual(check.frame, CGRect(x: 96, y: 96, width: 22, height: 22))
        configure(marked, tier: .threeColumns)
        XCTAssertEqual(tile.subviews.count, 5)
        XCTAssertTrue(tile.subviews[1] is UIImageView)
        XCTAssertTrue(tile.subviews[2] is MomentsWriterDotView)
        let media = try XCTUnwrap(tile.subviews[3] as? MomentsMediaBadgeView)
        XCTAssertTrue(tile.subviews.last === check)
        XCTAssertFalse(media.isHidden)
        XCTAssertTrue(check.isHidden)
        tile.setSelectionState(isSelecting: true, isSelected: true)
        tile.layoutIfNeeded()
        XCTAssertTrue(media.isHidden)
        tile.setSelectionState(isSelecting: false, isSelected: false)
        tile.layoutIfNeeded()
        XCTAssertFalse(media.isHidden)
        XCTAssertGreaterThan(media.bounds.width, 0)
        XCTAssertNil(tile.hitTest(CGPoint(x: 110, y: 110), with: nil))
        configure(marked, tier: .nineColumns)
        XCTAssertTrue(tile.subviews.dropFirst().allSatisfy { $0.isHidden })
        configure(plain, tier: .threeColumns)
        XCTAssertTrue(tile.subviews.dropFirst().allSatisfy { $0.isHidden })
        configure(marked, tier: .threeColumns)
        XCTAssertTrue(tile.subviews[3] === media)
        XCTAssertTrue(tile.subviews.last === check)
        tile.cancelLoad()
    }

    /// A tile's first picture takes the grey's place at once: a screenful of
    /// tiles each fading in on its own reads as flicker.
    func testATilesFirstPictureIsThereAtOnce() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIViewController()
        window.isHidden = false
        windows.append(window)
        let tile = MomentsPhotoTileView(frame: CGRect(x: 0, y: 0, width: 124, height: 124))
        window.rootViewController?.view.addSubview(tile)
        let thumbnails = try makeThumbnails()
        let photo = makeSection(id: "first", count: 1).photos[0]
        tile.configure(photo: photo, tier: .threeColumns, thumbnails: thumbnails, actions: nil,
                       displayScale: 3, reduceMotion: false)
        tile.cancelLoad()
        XCTAssertNil(tile.shownImage)
        XCTAssertNotNil(tile.window)

        let size = CGSize(width: 8, height: 8)
        let picture: UIImage = UIGraphicsImageRenderer(size: size).image { (context: UIGraphicsImageRendererContext) in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        tile.show(picture, animated: true)

        let imageView = try XCTUnwrap(tile.subviews.first?.subviews.first as? UIImageView)
        XCTAssertTrue(tile.shownImage === picture)
        XCTAssertEqual(imageView.alpha, 1)
        XCTAssertNil(imageView.layer.animation(forKey: "opacity"), "the first picture must not fade in from the grey")
    }

    func testRepeatedTileLayoutKeepsBadgeGeometryUntilSizeOrTierChanges() throws {
        let tile = MomentsPhotoTileView(frame: CGRect(x: 0, y: 0, width: 124, height: 124))
        let thumbnails = try makeThumbnails()
        let photo = makeSection(id: "resize", count: 1).photos[0]
        func layout(_ tier: MomentsGridZoomTier, selected: Bool) {
            tile.configure(photo: photo, tier: tier, thumbnails: thumbnails, actions: nil,
                           displayScale: 3, reduceMotion: true, isSelecting: selected, isSelected: selected)
            tile.layoutIfNeeded()
        }
        layout(.threeColumns, selected: false)
        layout(.threeColumns, selected: false)
        tile.bounds.size = CGSize(width: 84, height: 84)
        layout(.fiveColumns, selected: false)
        XCTAssertEqual(tile.subviews.first?.frame, tile.bounds)
        layout(.fiveColumns, selected: true)
        let badge = try XCTUnwrap(tile.subviews.last as? MomentsSelectionBadgeView)
        let ring = try XCTUnwrap(badge.layer.sublayers?.first as? CAShapeLayer)
        let path = try XCTUnwrap(ring.path)
        badge.setNeedsLayout()
        badge.layoutIfNeeded()
        XCTAssertTrue(ring.path === path)
        XCTAssertEqual(badge.frame, CGRect(x: 62, y: 62, width: 18, height: 18))
        layout(.nineColumns, selected: true)
        XCTAssertEqual(badge.frame, CGRect(x: 68, y: 68, width: 14, height: 14))
        XCTAssertEqual(ring.path?.boundingBox, badge.bounds)
        tile.cancelLoad()
    }

    // MARK: Helpers

    private func makeGrid(
        sectionSizes: [Int],
        tier: MomentsGridZoomTier,
        router: PhoneRouter? = nil,
        reduceMotion: Bool = true,
        onTierChange: @escaping (MomentsGridZoomTier, MomentsGridZoomTier) -> Void = { _, _ in }
    ) throws -> MomentsGridController {
        let controller = MomentsGridController()
        let sections: [MomentsGridSection] = sectionSizes.indices.map { (index: Int) -> MomentsGridSection in
            makeSection(id: "s\(index)", count: sectionSizes[index])
        }
        controller.update(MomentsGridController.Inputs(
            sections: sections,
            sectionsVersion: 1,
            tier: tier,
            header: AnyView(Text(verbatim: "Moments").font(.largeTitle)),
            headerKey: 1,
            isPinchEnabled: true,
            reduceMotion: reduceMotion,
            locale: Locale(identifier: "en_US"),
            calendar: Calendar(identifier: .gregorian),
            thumbnails: try makeThumbnails(),
            actions: nil,
            shelf: nil,
            router: router,
            tabBar: nil,
            onTierChange: onTierChange
        ))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        controller.view.layoutIfNeeded()
        controller.collectionView.layoutIfNeeded()
        XCTAssertEqual(controller.collectionView.bounds.width, 402)
        return controller
    }

    private func makeThumbnails() throws -> PhoneThumbnails {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        Self.containers.append(container)
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "MomentsGridViewTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        folders.append(folder)
        return PhoneThumbnails(
            store: LibraryStore(),
            context: container.mainContext,
            cache: ThumbnailCache(directory: folder, photos: nil)
        )
    }

    private func makeSection(id: String, count: Int) -> MomentsGridSection {
        MomentsGridSection(
            id: id,
            chapterID: id,
            title: "Chapter \(id)",
            startDate: nil,
            endDate: nil,
            isShared: true,
            photos: (0..<count).map { (item: Int) in
                MomentsPhotoEntry(
                    id: "\(id)-\(item)",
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

private final class SyntheticPhotoDismissPanRecognizer: UIPanGestureRecognizer {
    var syntheticTouchCount: Int = 1
    var syntheticLocation: CGPoint = .zero
    var syntheticTranslation: CGPoint = .zero
    var syntheticVelocity: CGPoint = .zero

    override var numberOfTouches: Int {
        syntheticTouchCount
    }

    override func location(in view: UIView?) -> CGPoint {
        syntheticLocation
    }

    override func translation(in view: UIView?) -> CGPoint {
        syntheticTranslation
    }

    override func velocity(in view: UIView?) -> CGPoint {
        syntheticVelocity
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
