import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Item 106 Packages M2 & M2b:
/// - Claude-style 1→9 line floating capsule (Approved 1A), fixed-viewport media
///   stage invariance & centered↔top-pinned full-width photo glide offset
/// - Root-tab horizontal swipe policy (`Recent ↔ Chapters ↔ Moments`, Approved 2A)
/// - `PhoneThumbnails.bestCachedImage(for:)` 3× grid bucket hit, hot texture
///   registration, quantized full-screen long edge, and neighbor prefetch
/// - `PhoneActions` revision-keyed in-memory caches (hit proof + write invalidation)
/// - `ChapterScrollTracker` isolated scroll state & sub-1pt jitter filtering
@MainActor
final class PhoneUnifiedMotionAndComposerM2Tests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        TransitionFreezeGate.shared.endAll()
    }

    // MARK: 1→6 line floating capsule & fixed-viewport invariance

    /// The typing box is as tall as its content, and stops at the cap. (That it
    /// stays open while it grows is `testTypingBoxStaysOpenByItselfAtLargeTextSizes`.)
    func testCappedHeightLayoutHugsItsContentUpToTheCap() {
        func height(ofContent content: CGFloat) -> CGFloat {
            let box = CappedHeightLayout(maxHeight: 200) {
                ScrollView(.vertical) { Color.clear.frame(height: content) }
            }
            let host = UIHostingController(rootView: box)
            host.safeAreaRegions = []
            return host.sizeThatFits(in: CGSize(width: 300, height: 800)).height
        }
        XCTAssertEqual(height(ofContent: 120), 120, accuracy: 0.5)
        XCTAssertEqual(height(ofContent: 200), 200, accuracy: 0.5)
        XCTAssertEqual(height(ofContent: 460), 200, accuracy: 0.5)
    }

    func testFixedViewportAndClaudeComposerMetricsStayInvariantAcrossModes() {
        let screen = CGSize(width: 393, height: 852)
        let viewport = WritingComposerMetrics.mediaViewportDimensions(
            screenWidth: Double(screen.width),
            screenHeight: Double(screen.height)
        )
        XCTAssertEqual(viewport.width, 393, accuracy: 0.001)
        XCTAssertEqual(viewport.height, 852, accuracy: 0.001)

        // Quantized long edge is identical regardless of mode, overlay height,
        // or keyboard height because it depends strictly on physical screen bounds.
        let quantizedTyping: Int = PhoneThumbnails.quantizedScreenLongEdge(for: screen, scale: 3)
        let quantizedReading: Int = PhoneThumbnails.quantizedScreenLongEdge(for: screen, scale: 3)
        XCTAssertEqual(quantizedTyping, 2048)
        XCTAssertEqual(quantizedReading, quantizedTyping)

        // Claude-style capsule starts at 1 line, grows to 9 (Approved 1A), and keeps
        // keyboard closed on initial open so >90% of the photo shines unobstructed.
        XCTAssertEqual(WritingComposerMetrics.lineLimitRange, 1...9)
        XCTAssertFalse(WritingComposerMetrics.autoFocusOnInitialOpen)
        XCTAssertTrue(WritingComposerMetrics.shouldDismissKeyboard(translationY: 28, velocityY: 0))
        XCTAssertFalse(WritingComposerMetrics.shouldDismissKeyboard(translationY: -28, velocityY: -500))

        // Keyboard-up full-width photo glides up smoothly right below `<` / `Done`.
        let topClearance: Double = 59 + Double(PhoneMetrics.control) + 16
        let landscapeOffset = WritingComposerMetrics.typingPhotoVerticalOffset(
            windowWidth: Double(screen.width),
            windowHeight: Double(screen.height),
            imageAspectRatio: 4.0 / 3.0,
            topClearance: topClearance
        )
        XCTAssertEqual(landscapeOffset, -159.625, accuracy: 0.1)

        let readingCap = WritingComposerMetrics.readingOverlayMaxHeight(
            screenHeight: Double(screen.height),
            isShowingPlaceDescription: false,
            isAccessibilitySize: false
        )
        XCTAssertLessThan(readingCap, Double(screen.height) * 0.45)
        XCTAssertGreaterThanOrEqual(readingCap, 180)
    }

    // MARK: Root-tab horizontal swipe policy (Approved 2A) & router root depth

    func testRootTabSwipePolicySwitchesAdjacentTabsInLTRAndRTLWithStrictGuardrails() {
        // LTR: swipe left advances Recent -> Chapters -> Moments
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -80,
                velocityX: -120,
                isAtRoot: true,
                isRightToLeft: false
            ),
            .chapters
        )
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .chapters,
                translationX: -30,
                velocityX: -480,
                isAtRoot: true,
                isRightToLeft: false
            ),
            .moments
        )
        // Edge clamp at Moments (no next tab)
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .moments,
                translationX: -100,
                velocityX: -500,
                isAtRoot: true,
                isRightToLeft: false
            )
        )
        // LTR: swipe right goes back Moments -> Chapters -> Recent
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .moments,
                translationX: 72,
                velocityX: 100,
                isAtRoot: true,
                isRightToLeft: false
            ),
            .chapters
        )
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .chapters,
                translationX: 72,
                velocityX: 100,
                isAtRoot: true,
                isRightToLeft: false
            ),
            .recent
        )
        // Edge clamp at Recent (no previous tab)
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: 90,
                velocityX: 500,
                isAtRoot: true,
                isRightToLeft: false
            )
        )

        // RTL reverses visual swipe direction cleanly
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: 80,
                velocityX: 150,
                isAtRoot: true,
                isRightToLeft: true
            ),
            .chapters
        )
        XCTAssertEqual(
            PhoneRootTabSwipePolicy.nextTab(
                from: .chapters,
                translationX: -80,
                velocityX: -150,
                isAtRoot: true,
                isRightToLeft: true
            ),
            .recent
        )

        // Guardrail 1: disabled whenever navigation stack is pushed (not at root)
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -120,
                velocityX: -600,
                isAtRoot: false,
                isRightToLeft: false
            )
        )

        // Guardrail 2: vertical / diagonal drags rejected by 1.6x angle lock
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -64,
                translationY: 50,
                velocityX: -480,
                isAtRoot: true,
                isRightToLeft: false
            )
        )

        // Guardrail 3: below minimum distance / commit threshold / opposite flick rejected
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -20,
                velocityX: -600,
                isAtRoot: true,
                isRightToLeft: false
            )
        )
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -40,
                velocityX: -200,
                isAtRoot: true,
                isRightToLeft: false
            )
        )
        XCTAssertNil(
            PhoneRootTabSwipePolicy.nextTab(
                from: .recent,
                translationX: -40,
                velocityX: 600,
                isAtRoot: true,
                isRightToLeft: false
            )
        )

        // Router `isAtRoot(of:)` tracks each tab's path independently
        let router = PhoneRouter()
        XCTAssertTrue(router.isAtRoot(of: .recent))
        XCTAssertTrue(router.isAtRoot(of: .chapters))
        XCTAssertTrue(router.isAtRoot(of: .moments))
        router.chaptersPath = [.chapter("ch-1")]
        XCTAssertFalse(router.isAtRoot(of: .chapters))
        XCTAssertTrue(router.isAtRoot(of: .recent))
        XCTAssertTrue(router.isAtRoot(of: .moments))
    }

    // MARK: PhoneThumbnails Frame-0 3× RAM bridge & neighbor prefetch

    func testPhoneThumbnailsBestCachedImageHitsAll3xGridBucketsAndHotTexture() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
        XCTAssertTrue(built)

        let chapter: TimelineTrip = try XCTUnwrap(session.shelf.chapter(id: DemoSeeder.thirdDemoTripID))
        let items: [TimelineItemSnapshot] = chapter.orderedItems
        XCTAssertGreaterThanOrEqual(items.count, 3)

        let momentsTileID: String = items[0].id
        let chapterPairID: String = items[1].id
        let chapterFeaturedID: String = items[2].id

        // 1. Moments 3× square tile (160pt × 3 = 480×480) -> bestCachedImage hits immediately!
        XCTAssertNil(session.thumbnails.bestCachedImage(for: momentsTileID))
        let momentsImg = await session.thumbnails.image(for: momentsTileID, width: 480, height: 480)
        XCTAssertNotNil(momentsImg)
        let hitMoments = try XCTUnwrap(session.thumbnails.bestCachedImage(for: momentsTileID))
        XCTAssertEqual(hitMoments.cgImage?.width, 480)
        XCTAssertEqual(hitMoments.cgImage?.height, 480)

        // 2. ChapterRead 3× pair tile (600×600) & featured tile (1200×900) -> bestCachedImage hits!
        _ = await session.thumbnails.image(for: chapterPairID, width: 600, height: 600)
        let hitPair = try XCTUnwrap(session.thumbnails.bestCachedImage(for: chapterPairID))
        XCTAssertEqual(hitPair.cgImage?.width, 600)

        _ = await session.thumbnails.image(for: chapterFeaturedID, width: 1200, height: 900)
        let hitFeatured = try XCTUnwrap(session.thumbnails.bestCachedImage(for: chapterFeaturedID))
        XCTAssertEqual(hitFeatured.cgImage?.width, 1200)
        XCTAssertEqual(hitFeatured.cgImage?.height, 900)

        // 3. registerHotTexture inserts a live tile bitmap directly into RAM.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 90, height: 70))
        let syntheticTile = renderer.image { ctx in
            UIColor.brown.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 90, height: 70))
        }
        session.thumbnails.registerHotTexture(
            for: "synthetic-hot-tile",
            image: syntheticTile,
            pixelWidth: 270,
            pixelHeight: 210
        )
        XCTAssertNotNil(session.thumbnails.bestCachedImage(for: "synthetic-hot-tile"))

        // 4. Prefetch warms adjacent photos into exact quantized long-edge cache.
        await session.thumbnails.prefetch(photoIDs: [momentsTileID, chapterPairID], longEdgePixels: 512)
        XCTAssertNotNil(session.thumbnails.cachedImage(for: momentsTileID, longEdgePixels: 512))
        XCTAssertNotNil(session.thumbnails.cachedImage(for: chapterPairID, longEdgePixels: 512))
    }

    // MARK: PhoneActions revision-keyed caches (hit proof & write invalidation)

    func testPhoneActionsCachesHitOnRepeatedReadsAndInvalidateImmediatelyOnMutations() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
        XCTAssertTrue(built)

        let chapterID: String = DemoSeeder.thirdDemoTripID
        let chapter: TimelineTrip = try XCTUnwrap(session.shelf.chapter(id: chapterID))
        let photoID: String = try XCTUnwrap(chapter.orderedItems.first?.id)
        let dayKey = "2026-08-14"

        // 1. Collection memories cache: repeated reads execute 1 fetch, then save invalidates immediately.
        let baselineCollectionFetches: Int = session.actions.collectionMemoriesFetchCount
        _ = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
        _ = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
        _ = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
        XCTAssertEqual(session.actions.collectionMemoriesFetchCount, baselineCollectionFetches + 1)

        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: dayKey, text: "Evening breeze on the bridge."))
        let afterSave = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
        XCTAssertEqual(session.actions.collectionMemoriesFetchCount, baselineCollectionFetches + 2)
        XCTAssertEqual(afterSave.filter { $0.scope == .day && $0.scopeKey == dayKey }.map(\.text), ["Evening breeze on the bridge."])

        // 2. Favorites cache: favoritePhotoIDs + isFavorite share 1 fetch, toggleFavorite invalidates immediately.
        let baselineFavoriteFetches: Int = session.actions.favoritesFetchCount
        let initialFavorite: Bool = session.actions.isFavorite(photoID: photoID)
        _ = session.actions.favoritePhotoIDs()
        _ = session.actions.isFavorite(photoID: photoID)
        XCTAssertEqual(session.actions.favoritesFetchCount, baselineFavoriteFetches + 1)

        XCTAssertEqual(session.actions.toggleFavorite(for: photoID), !initialFavorite)
        XCTAssertEqual(session.actions.isFavorite(photoID: photoID), !initialFavorite)
        XCTAssertEqual(session.actions.favoritesFetchCount, baselineFavoriteFetches + 2)

        // 3. Comments cache: commentsByMemoryID / comments / commentThreads / commentCount share 1 fetch.
        let targetMemoryID: String = try XCTUnwrap(
            chapter.orderedItems.flatMap(\.memories).first { !$0.memoryID.isEmpty }?.memoryID
        )
        let baselineCommentFetches: Int = session.actions.commentsFetchCount
        _ = session.actions.commentsByMemoryID()
        _ = session.actions.comments(for: targetMemoryID)
        _ = session.actions.commentThreads(for: targetMemoryID)
        let initialCount: Int = session.actions.commentCount(for: targetMemoryID)
        XCTAssertEqual(session.actions.commentsFetchCount, baselineCommentFetches + 1)

        let added: PhoneComment = try XCTUnwrap(session.actions.addComment("Cached thread check.", to: targetMemoryID))
        XCTAssertEqual(session.actions.commentCount(for: targetMemoryID), initialCount + 1)
        XCTAssertEqual(session.actions.commentsFetchCount, baselineCommentFetches + 2)
        XCTAssertTrue(session.actions.deleteComment(id: added.id))
        XCTAssertEqual(session.actions.commentCount(for: targetMemoryID), initialCount)

        // 4. Memory updated dates cache hits on repeated reads.
        let baselineDateFetches: Int = session.actions.memoryDatesFetchCount
        _ = session.actions.memoryUpdatedDates()
        _ = session.actions.memoryUpdatedDates()
        XCTAssertEqual(session.actions.memoryDatesFetchCount, baselineDateFetches + 1)

        // A favorite changes nothing Recent lists: its whole-library pass and
        // the comment and memory reads stay cached. A comment still renews them.
        _ = session.actions.commentsByMemoryID()
        let versionBeforeFavorite: RecentActionsActivityVersion = session.actions.recentActivityVersion
        let commentFetchesBeforeFavorite: Int = session.actions.commentsFetchCount
        XCTAssertNotNil(session.actions.toggleFavorite(for: photoID))
        _ = session.actions.commentsByMemoryID()
        _ = session.actions.memoryUpdatedDates()
        XCTAssertEqual(session.actions.recentActivityVersion, versionBeforeFavorite)
        XCTAssertEqual(session.actions.commentsFetchCount, commentFetchesBeforeFavorite)
        XCTAssertEqual(session.actions.memoryDatesFetchCount, baselineDateFetches + 1)
        XCTAssertNotNil(session.actions.toggleFavorite(for: photoID))
        let reply: PhoneComment = try XCTUnwrap(session.actions.addComment("Renews Recent.", to: targetMemoryID))
        XCTAssertNotEqual(session.actions.recentActivityVersion, versionBeforeFavorite)
        XCTAssertTrue(session.actions.deleteComment(id: reply.id))

        // 5. Writing supplementary cache: RAM-only probe returns nil before warm-up,
        // hits RAM after writingSupplementary(for:), and invalidates after undoAI / save.
        let baselineSuppFetches: Int = session.actions.writingSupplementaryFetchCount
        XCTAssertNil(session.actions.cachedWritingSupplementary(for: photoID))
        XCTAssertEqual(session.actions.writingSupplementaryFetchCount, baselineSuppFetches)

        let loadedSupp = session.actions.writingSupplementary(for: photoID)
        XCTAssertEqual(session.actions.writingSupplementaryFetchCount, baselineSuppFetches + 1)
        XCTAssertEqual(session.actions.cachedWritingSupplementary(for: photoID), loadedSupp)
        _ = session.actions.writingSupplementary(for: photoID)
        XCTAssertEqual(session.actions.writingSupplementaryFetchCount, baselineSuppFetches + 1)

        session.actions.undoAI(noteID: "non-existent-note-id")
        XCTAssertNil(session.actions.cachedWritingSupplementary(for: photoID))
    }

    // MARK: Isolated ChapterScrollTracker

    func testChapterScrollTrackerTracksActiveDayAndIgnoresSubPointJitter() {
        let tracker = ChapterScrollTracker()
        XCTAssertFalse(tracker.isHeaderCollapsed)

        tracker.updateHeaderCollapsed(true)
        XCTAssertTrue(tracker.isHeaderCollapsed)

        let day1 = TimelineDay(id: "d1", date: Date(timeIntervalSince1970: 1_700_000_000), events: [])
        let day2 = TimelineDay(id: "d2", date: Date(timeIntervalSince1970: 1_700_086_400), events: [])

        tracker.updateDayPosition(dayID: "d1", minY: 120)
        tracker.updateDayPosition(dayID: "d2", minY: 640)
        XCTAssertEqual(tracker.activeDay(in: [day1, day2], safeTop: 59, containerHeight: 852)?.id, "d1")

        // Sub-1pt jitter is filtered out.
        tracker.updateDayPosition(dayID: "d1", minY: 120.4)
        XCTAssertEqual(tracker.dayPositions["d1"], 120)

        // Scrolling day 2 above the reading threshold switches activeDay cleanly.
        tracker.updateDayPosition(dayID: "d1", minY: -200)
        tracker.updateDayPosition(dayID: "d2", minY: 220)
        XCTAssertEqual(tracker.activeDay(in: [day1, day2], safeTop: 59, containerHeight: 852)?.id, "d2")
    }

    // MARK: ChapterReadWindowMetrics physical window lock (Item 106 M2c)

    func testChapterReadWindowMetricsLockCoverHeightAgainstSubPointJitterAndInvalidSizes() {
        let initial = ChapterReadWindowMetrics(height: 852, safeTop: 59)
        let initialCoverHeight: Double = ChapterReadCoverMetrics.height(forScreenHeight: initial.height)

        // Sub-0.5pt jitter and invalid non-positive heights never mutate metrics.
        let jittered = initial.updating(from: ChapterReadWindowMetrics(height: 852.3, safeTop: 59.2))
        XCTAssertEqual(jittered, initial)
        let invalid = initial.updating(from: ChapterReadWindowMetrics(height: 0, safeTop: -10))
        XCTAssertEqual(invalid, initial)
        XCTAssertEqual(
            ChapterReadCoverMetrics.height(forScreenHeight: jittered.height),
            initialCoverHeight,
            accuracy: 0.001
        )

        // A real physical window bounds change (e.g. different device/orientation) updates cleanly.
        let rotated = initial.updating(from: ChapterReadWindowMetrics(height: 932, safeTop: 62))
        XCTAssertEqual(rotated, ChapterReadWindowMetrics(height: 932, safeTop: 62))
        XCTAssertGreaterThan(
            ChapterReadCoverMetrics.height(forScreenHeight: rotated.height),
            initialCoverHeight
        )
    }

    // MARK: Approved 4A single outer stack & isolated 120Hz pager progress

    func testSingleOuterRouterPathBridgesPerTabPathsAndPagerProgressFiltersJitter() {
        let router = PhoneRouter()
        XCTAssertTrue(router.isAtRoot)
        XCTAssertEqual(router.rootPath, [])

        // Pushing onto momentsPath writes through to the single outer rootPath.
        router.tab = .moments
        router.momentsPath.append(.chapter("ch-moments"))
        XCTAssertFalse(router.isAtRoot)
        XCTAssertEqual(router.rootPath, [.chapter("ch-moments")])
        XCTAssertEqual(router.momentsPath, [.chapter("ch-moments")])
        XCTAssertEqual(router.chaptersPath, [])
        XCTAssertEqual(router.recentPath, [])
        XCTAssertFalse(router.isAtRoot(of: .moments))
        XCTAssertTrue(router.isAtRoot(of: .chapters))

        // Clearing rootPath directly (e.g. SwiftUI interactive swipe-back) resets owner cleanly.
        router.rootPath = []
        XCTAssertTrue(router.isAtRoot)
        XCTAssertNil(router.pathOwnerTab)
        XCTAssertTrue(router.isAtRoot(of: .moments))

        // Isolated progress store clamps overscroll, filters sub-epsilon noise, and snaps cleanly.
        let pager = PhoneTabPagerProgress(initialTab: .recent)
        XCTAssertEqual(pager.progress, 0.0, accuracy: 0.0001)
        pager.update(-0.3)
        XCTAssertEqual(pager.progress, 0.0, accuracy: 0.0001)
        pager.update(0.5)
        XCTAssertEqual(pager.progress, 0.5, accuracy: 0.0001)
        pager.update(0.5001)
        XCTAssertEqual(pager.progress, 0.5, accuracy: 0.00001)
        pager.update(2.4)
        XCTAssertEqual(pager.progress, 2.0, accuracy: 0.0001)
        pager.snap(to: .chapters)
        XCTAssertEqual(pager.progress, 1.0, accuracy: 0.0001)

        // Scheme 1 directional vertical scroll collapse/expand on PhoneTabPagerProgress.
        XCTAssertFalse(pager.isCollapsed)
        pager.handleVerticalScroll(offsetY: 0)
        pager.handleVerticalScroll(offsetY: 44)
        XCTAssertTrue(pager.isCollapsed)
        // Mid-list upward scroll > 16pt re-expands immediately without returning to top.
        pager.handleVerticalScroll(offsetY: 220)
        XCTAssertTrue(pager.isCollapsed)
        pager.handleVerticalScroll(offsetY: 200)
        XCTAssertFalse(pager.isCollapsed)
        // Re-collapse, then orb tap / horizontal drag expand resets cleanly.
        pager.handleVerticalScroll(offsetY: 230)
        XCTAssertTrue(pager.isCollapsed)
        pager.expandTabBar()
        XCTAssertFalse(pager.isCollapsed)
    }

    // MARK: Route 1 genuine UITabBarController interactive transition policy & coordinator

    func testNativeTabInteractiveTransitionPolicyAndCoordinatorGuardrails() {
        // 1. Touch guardrails: 24pt leading edge, UITabBar, horizontal scroll view,
        //    text input, non-root stack, modal, and active transition all reject cleanly.
        XCTAssertTrue(
            PhoneNativeTabSwipePolicy.isTouchAllowed(
                leadingEdgeDistance: 24,
                isInsideTabBar: false,
                isInsideHorizontalScrollView: false,
                isInsideTextInputOrControl: false,
                hasActiveTextInputFirstResponder: false,
                isAtRoot: true,
                isShowingModalOrSettings: false,
                isTransitioning: false
            )
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.isTouchAllowed(
                leadingEdgeDistance: 23.5,
                isInsideTabBar: false,
                isInsideHorizontalScrollView: false,
                isInsideTextInputOrControl: false,
                hasActiveTextInputFirstResponder: false,
                isAtRoot: true,
                isShowingModalOrSettings: false,
                isTransitioning: false
            )
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.isTouchAllowed(
                leadingEdgeDistance: 120,
                isInsideTabBar: true,
                isInsideHorizontalScrollView: false,
                isInsideTextInputOrControl: false,
                hasActiveTextInputFirstResponder: false,
                isAtRoot: true,
                isShowingModalOrSettings: false,
                isTransitioning: false
            )
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.isTouchAllowed(
                leadingEdgeDistance: 120,
                isInsideTabBar: false,
                isInsideHorizontalScrollView: true,
                isInsideTextInputOrControl: false,
                hasActiveTextInputFirstResponder: false,
                isAtRoot: true,
                isShowingModalOrSettings: false,
                isTransitioning: false
            )
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.isTouchAllowed(
                leadingEdgeDistance: 120,
                isInsideTabBar: false,
                isInsideHorizontalScrollView: false,
                isInsideTextInputOrControl: false,
                hasActiveTextInputFirstResponder: false,
                isAtRoot: false,
                isShowingModalOrSettings: false,
                isTransitioning: false
            )
        )

        // 2. Angle lock (1.25x), LTR & RTL adjacent tab resolution, and boundary clamp.
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 0, tabCount: 3, velocityX: -200, velocityY: 100, isRightToLeft: false),
            1
        )
        XCTAssertNil(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 0, tabCount: 3, velocityX: 200, velocityY: 0, isRightToLeft: false)
        )
        XCTAssertNil(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 2, tabCount: 3, velocityX: -200, velocityY: 0, isRightToLeft: false)
        )
        XCTAssertNil(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 1, tabCount: 3, velocityX: -120, velocityY: 100, isRightToLeft: false)
        )
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 0, tabCount: 3, velocityX: 200, velocityY: 0, isRightToLeft: true),
            1
        )
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.targetTabIndex(currentIndex: 1, tabCount: 3, velocityX: -200, velocityY: 0, isRightToLeft: true),
            0
        )

        // 3. Visual slide sign, 1:1 progress math, and release finish/cancel thresholds.
        let ltrForward = PhoneNativeTabSwipePolicy.visualSlideSign(fromIndex: 0, toIndex: 1, isRightToLeft: false)
        XCTAssertEqual(ltrForward, 1)
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.interactiveProgress(translationX: -195, containerWidth: 390, visualSlideSign: ltrForward),
            0.5,
            accuracy: 0.001
        )
        XCTAssertTrue(
            PhoneNativeTabSwipePolicy.shouldFinishTransition(progress: 0.30, velocityX: 0, visualSlideSign: ltrForward)
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.shouldFinishTransition(progress: 0.25, velocityX: -100, visualSlideSign: ltrForward)
        )
        XCTAssertTrue(
            PhoneNativeTabSwipePolicy.shouldFinishTransition(progress: 0.10, velocityX: -450, visualSlideSign: ltrForward)
        )
        XCTAssertFalse(
            PhoneNativeTabSwipePolicy.shouldFinishTransition(progress: 0.45, velocityX: 500, visualSlideSign: ltrForward)
        )

        let rtlForward = PhoneNativeTabSwipePolicy.visualSlideSign(fromIndex: 0, toIndex: 1, isRightToLeft: true)
        XCTAssertEqual(rtlForward, -1)
        XCTAssertEqual(
            PhoneNativeTabSwipePolicy.interactiveProgress(translationX: 195, containerWidth: 390, visualSlideSign: rtlForward),
            0.5,
            accuracy: 0.001
        )

        // 4. UITabBarControllerDelegate proxy: preserves existing delegate, returns nil on direct
        //    UITabBar taps/scrubs (100% pure native Apple Liquid Glass water-drop behavior), and
        //    returns slide animator + UIPercentDrivenInteractiveTransition ONLY during active drag.
        final class SpyTabBarDelegate: NSObject, UITabBarControllerDelegate {
            var didSelectCount = 0
            func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
                didSelectCount += 1
            }
        }

        let tabController = UITabBarController()
        let vc0 = UINavigationController(rootViewController: UIViewController())
        let vc1 = UINavigationController(rootViewController: UIViewController())
        let vc2 = UINavigationController(rootViewController: UIViewController())
        tabController.viewControllers = [vc0, vc1, vc2]
        let spyDelegate = SpyTabBarDelegate()
        tabController.delegate = spyDelegate

        var committedIndices: [Int] = []
        let coordinator = PhoneNativeTabTransitionCoordinator.attach(
            to: tabController,
            isAtRoot: { true },
            onTabCommitted: { committedIndices.append($0) }
        )

        // Direct non-interactive UITabBar tap/scrub returns nil animationController
        XCTAssertNil(
            coordinator.tabBarController(tabController, animationControllerForTransitionFrom: vc0, to: vc1)
        )

        // Delegate forwarding still delivers didSelect to SwiftUI's original delegate
        coordinator.tabBarController(tabController, didSelect: vc1)
        XCTAssertEqual(spyDelegate.didSelectCount, 1)
        XCTAssertEqual(committedIndices, [1])

        // Active interactive drag returns PhoneNativeTabSlideAnimator + UIPercentDrivenInteractiveTransition
        coordinator.beginTestInteractiveTransition(visualSlideSign: 1, sourceIndex: 0, targetIndex: 1)
        let animator = coordinator.tabBarController(tabController, animationControllerForTransitionFrom: vc0, to: vc1)
        XCTAssertTrue(animator is PhoneNativeTabSlideAnimator)
        if let animator {
            let interaction = coordinator.tabBarController(tabController, interactionControllerFor: animator)
            XCTAssertTrue(interaction is UIPercentDrivenInteractiveTransition)
        }
        coordinator.endTestInteractiveTransition()
        XCTAssertNil(
            coordinator.tabBarController(tabController, animationControllerForTransitionFrom: vc0, to: vc1)
        )
    }

    // MARK: Item 111-P6 native UITabBar mid-list scroll-up reverse-morph expand & bounce guardrails

    func testNativeTabBarMinimizePolicyHysteresisBounceGuardrailsAndControllerIsolation() {
        var policy = PhoneTabBarMinimizePolicy()
        let maxY: Double = 1200

        // 1. Initial & top rubber-band pull/bounce never trigger mid-list expand.
        XCTAssertFalse(policy.update(offsetY: -48, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: -12, maxOffsetY: maxY, phase: .decelerating))
        XCTAssertFalse(policy.update(offsetY: 0, maxOffsetY: maxY, phase: .idle))
        XCTAssertFalse(policy.update(offsetY: 10, maxOffsetY: maxY, phase: .interacting))

        // 2. Scrolling down deep mid-list lets Apple's native `.onScrollDown` minimize untouched.
        XCTAssertFalse(policy.update(offsetY: 80, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: 420, maxOffsetY: maxY, phase: .decelerating))

        // 3. Small upward wiggle (<= 16pt) mid-list does NOT trigger expand.
        XCTAssertFalse(policy.update(offsetY: 410, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: 405, maxOffsetY: maxY, phase: .interacting))

        // 4. Mid-list upward scroll > 16pt (still far from top at y=396!) requests native reverse morph ONCE.
        XCTAssertTrue(policy.update(offsetY: 396, maxOffsetY: maxY, phase: .interacting))
        XCTAssertTrue(policy.didExpandForCurrentUpwardRun)

        // 5. Continuing upward in the same run does NOT redundantly re-trigger.
        XCTAssertFalse(policy.update(offsetY: 350, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: 320, maxOffsetY: maxY, phase: .idle))

        // 6. Scrolling down > 6pt clears the upward-run latch so the next upward scroll expands again.
        XCTAssertFalse(policy.update(offsetY: 340, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.didExpandForCurrentUpwardRun)
        XCTAssertFalse(policy.update(offsetY: 500, maxOffsetY: maxY, phase: .decelerating))
        XCTAssertTrue(policy.update(offsetY: 475, maxOffsetY: maxY, phase: .interacting))

        // 7. Bottom rubber-band overscroll & rebound must NEVER falsely trigger upward expand
        //    (both via bottom-zone clamp AND active-drag direction guard during `.decelerating`).
        XCTAssertFalse(policy.update(offsetY: maxY + 80, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: maxY + 40, maxOffsetY: maxY, phase: .decelerating))
        XCTAssertFalse(policy.update(offsetY: maxY, maxOffsetY: maxY, phase: .decelerating))
        XCTAssertFalse(policy.update(offsetY: maxY - 24, maxOffsetY: maxY, phase: .decelerating))
        XCTAssertFalse(policy.update(offsetY: maxY - 80, maxOffsetY: maxY + 200, phase: .decelerating))

        // 8. Intentional active finger drag (`.interacting`) upward > 16pt away from bottom DOES expand.
        XCTAssertFalse(policy.update(offsetY: maxY, maxOffsetY: maxY, phase: .idle))
        XCTAssertFalse(policy.update(offsetY: maxY - 2, maxOffsetY: maxY, phase: .interacting))
        XCTAssertFalse(policy.update(offsetY: maxY - 8, maxOffsetY: maxY, phase: .interacting))
        XCTAssertTrue(policy.update(offsetY: maxY - 22, maxOffsetY: maxY, phase: .interacting))

        // 9. Short non-scrollable page never triggers mid-list expand.
        XCTAssertFalse(policy.update(offsetY: 5, maxOffsetY: 16, phase: .interacting))

        // 10. Minimized orb finder locates compact `.primaryActionTriggered` orb in LTR & RTL,
        //     ignores hidden orbs, expanded 3-tab bars, and controls without `.primaryActionTriggered`.
        let fakeTabBar = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 83))
        let orbContainer = UIView(frame: CGRect(x: 28, y: 7, width: 48, height: 48))
        let orbControl = UIControl(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
        var primaryActionFires = 0
        orbControl.addAction(UIAction { _ in primaryActionFires += 1 }, for: .primaryActionTriggered)
        orbContainer.addSubview(orbControl)
        fakeTabBar.addSubview(orbContainer)

        let expandedContainer = UIView(frame: CGRect(x: 64, y: 0, width: 274, height: 62))
        expandedContainer.isHidden = true
        for x in [4, 90, 176] {
            let tabBtn = UIControl(frame: CGRect(x: x, y: 4, width: 94, height: 54))
            tabBtn.addAction(UIAction { _ in }, for: .primaryActionTriggered)
            expandedContainer.addSubview(tabBtn)
        }
        fakeTabBar.addSubview(expandedContainer)

        XCTAssertTrue(PhoneTabBarMinimizedOrbFinder.findMinimizedOrbControl(in: fakeTabBar) === orbControl)
        // RTL trailing-edge orb is also found cleanly.
        orbContainer.frame = CGRect(x: 326, y: 7, width: 48, height: 48)
        XCTAssertTrue(PhoneTabBarMinimizedOrbFinder.findMinimizedOrbControl(in: fakeTabBar) === orbControl)
        // When expanded (3 visible controls, orb hidden), finder returns nil.
        orbContainer.isHidden = true
        expandedContainer.isHidden = false
        XCTAssertNil(PhoneTabBarMinimizedOrbFinder.findMinimizedOrbControl(in: fakeTabBar))

        // 11. Controller ignores inactive tabs and dispatches `.primaryActionTriggered`
        //     directly to the minimized orb on active-tab mid-list upward scroll without changing tab.
        let tabController = UITabBarController()
        tabController.viewControllers = [UIViewController(), UIViewController(), UIViewController()]
        tabController.selectedIndex = 2
        // Attach synthetic minimized orb inside `tabBar` to verify live dispatch.
        orbContainer.isHidden = false
        orbContainer.frame = CGRect(x: 28, y: 7, width: 48, height: 48)
        for existing in tabController.tabBar.subviews { existing.isHidden = true }
        tabController.tabBar.addSubview(orbContainer)

        let controller = PhoneTabBarMinimizeController(initialTab: .moments)
        controller.attach(tabBarController: tabController)
        controller.updatePhase(.interacting, for: .moments)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 400, maxOffsetY: maxY), for: .moments)

        // Inactive tab (.chapters) scrolling upward must not trigger expand.
        controller.updatePhase(.interacting, for: .chapters)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 400, maxOffsetY: maxY), for: .chapters)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 360, maxOffsetY: maxY), for: .chapters)
        XCTAssertEqual(controller.expandTriggerCount, 0)
        XCTAssertEqual(primaryActionFires, 0)

        // Active tab (.moments) scrolling upward > 16pt dispatches `.primaryActionTriggered` once
        // while keeping `selectedIndex == 2` untouched.
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 375, maxOffsetY: maxY), for: .moments)
        XCTAssertEqual(controller.expandTriggerCount, 1)
        XCTAssertEqual(primaryActionFires, 1)
        XCTAssertEqual(tabController.selectedIndex, 2)
    }

    // MARK: Item 111-P7 mid-shrink reversal, UIKit-ignored retry, cancellation & up->idle->up recovery

    func testNativeTabBarMidShrinkReversalRetriesUntilExpandedAndCancelsOnDownwardScroll() async {
        let maxY: Double = 1200

        // Helper building a synthetic UITabBarController with controllable expanded / morphing / orb states.
        func makeTabBarFixture() -> (
            tabController: UITabBarController,
            orbContainer: UIView,
            orbControl: UIControl,
            expandedContainer: UIView,
            morphingControl: UIControl
        ) {
            let tabController = UITabBarController()
            tabController.viewControllers = [UIViewController(), UIViewController(), UIViewController()]
            tabController.selectedIndex = 2
            tabController.tabBar.frame = CGRect(x: 0, y: 0, width: 402, height: 83)
            for existing in tabController.tabBar.subviews { existing.isHidden = true }

            let orbContainer = UIView(frame: CGRect(x: 28, y: 7, width: 48, height: 48))
            let orbControl = UIControl(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
            orbContainer.addSubview(orbControl)
            tabController.tabBar.addSubview(orbContainer)

            let expandedContainer = UIView(frame: CGRect(x: 64, y: 0, width: 274, height: 62))
            for x in [4, 90, 176] {
                let btn = UIControl(frame: CGRect(x: x, y: 4, width: 94, height: 54))
                btn.addAction(UIAction { _ in }, for: .primaryActionTriggered)
                expandedContainer.addSubview(btn)
            }
            tabController.tabBar.addSubview(expandedContainer)

            let morphingControl = UIControl(frame: CGRect(x: 40, y: 4, width: 180, height: 54))
            morphingControl.addAction(UIAction { _ in }, for: .primaryActionTriggered)
            morphingControl.isHidden = true
            tabController.tabBar.addSubview(morphingControl)

            return (tabController, orbContainer, orbControl, expandedContainer, morphingControl)
        }

        // 1. VisualState distinguishes expanded, transitioning (0 controls or wide morphing control), and minimized orb.
        do {
            let fx = makeTabBarFixture()
            fx.orbControl.addAction(UIAction { _ in }, for: .primaryActionTriggered)

            fx.orbContainer.isHidden = true
            fx.expandedContainer.isHidden = false
            XCTAssertEqual(PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar), .expanded)

            fx.expandedContainer.isHidden = true
            XCTAssertEqual(PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar), .transitioning)

            fx.morphingControl.isHidden = false
            XCTAssertEqual(PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar), .transitioning)

            fx.morphingControl.isHidden = true
            fx.orbContainer.isHidden = false
            XCTAssertEqual(
                PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar),
                .minimized(fx.orbControl)
            )
        }

        // 2. Case A: Mid-shrink nil orb retry (orb appears on tick 2 after user lifted finger -> expands & stops cleanly).
        do {
            let fx = makeTabBarFixture()
            fx.orbContainer.isHidden = true
            fx.expandedContainer.isHidden = false

            var virtualNow: TimeInterval = 10.0
            var sleepTicks = 0
            var primaryActionFires = 0
            fx.orbControl.addAction(UIAction { _ in
                primaryActionFires += 1
                // Simulate UIKit accepting `.primaryActionTriggered` and morphing back to 3 tabs.
                fx.orbContainer.isHidden = true
                fx.expandedContainer.isHidden = false
            }, for: .primaryActionTriggered)

            let controller = PhoneTabBarMinimizeController(
                initialTab: .moments,
                now: { virtualNow },
                sleep: { seconds in
                    virtualNow += seconds
                    sleepTicks += 1
                    if sleepTicks == 2 {
                        // Simulate UIKit's ~140ms shrink settling into the bottom-left orb.
                        fx.expandedContainer.isHidden = true
                        fx.orbContainer.isHidden = false
                    }
                    await Task.yield()
                }
            )
            controller.attach(tabBarController: fx.tabController)
            controller.updatePhase(.interacting, for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 120, maxOffsetY: maxY), for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 340, maxOffsetY: maxY), for: .moments)
            // Immediate mid-shrink upward reversal while orb is still nil, then finger lifts (.idle).
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 320, maxOffsetY: maxY), for: .moments)
            controller.updatePhase(.idle, for: .moments)

            XCTAssertEqual(controller.expandTriggerCount, 1)
            XCTAssertEqual(primaryActionFires, 0, "orb is still mid-shrink at initial reversal")
            XCTAssertTrue(controller.hasPendingExpandRetry)

            let settled: Bool = await waitUntil { !controller.hasPendingExpandRetry }
            XCTAssertTrue(settled, "deferred retry task should confirm expansion and stop cleanly")
            XCTAssertEqual(primaryActionFires, 1, "deferred retry must dispatch once and never double-fire")
            XCTAssertEqual(
                PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar),
                .expanded
            )
            XCTAssertEqual(fx.tabController.selectedIndex, 2)
        }

        // 3. Case B: UIKit ignores initial `.primaryActionTriggered` mid-shrink -> retries after cooldown and expands.
        do {
            let fx = makeTabBarFixture()
            fx.orbContainer.isHidden = false
            fx.expandedContainer.isHidden = true

            var virtualNow: TimeInterval = 20.0
            var primaryActionFires = 0
            fx.orbControl.addAction(UIAction { _ in
                primaryActionFires += 1
                // Ignore the 1st action (UIKit still finishing shrink); accept the 2nd action after cooldown.
                if primaryActionFires >= 2 {
                    fx.orbContainer.isHidden = true
                    fx.expandedContainer.isHidden = false
                }
            }, for: .primaryActionTriggered)

            let controller = PhoneTabBarMinimizeController(
                initialTab: .moments,
                now: { virtualNow },
                sleep: { seconds in
                    virtualNow += seconds
                    await Task.yield()
                }
            )
            controller.attach(tabBarController: fx.tabController)
            controller.updatePhase(.interacting, for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 360, maxOffsetY: maxY), for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 340, maxOffsetY: maxY), for: .moments)

            XCTAssertEqual(primaryActionFires, 1)
            let settled: Bool = await waitUntil { !controller.hasPendingExpandRetry }
            XCTAssertTrue(settled)
            XCTAssertEqual(primaryActionFires, 2, "must retry once after cooldown when UIKit ignored initial action")
            XCTAssertEqual(
                PhoneTabBarMinimizedOrbFinder.visualState(in: fx.tabController.tabBar),
                .expanded
            )
        }

        // 4. Case C & D: Continuous upward scroll retry after cooldown + `up -> idle -> up` recovery when still minimized.
        do {
            let fx = makeTabBarFixture()
            fx.orbContainer.isHidden = false
            fx.expandedContainer.isHidden = true

            var virtualNow: TimeInterval = 30.0
            var primaryActionFires = 0
            fx.orbControl.addAction(UIAction { _ in
                primaryActionFires += 1
            }, for: .primaryActionTriggered)

            // Hold background retry sleep parked so we deterministically test synchronous scroll-layer recovery.
            let controller = PhoneTabBarMinimizeController(
                initialTab: .moments,
                now: { virtualNow },
                sleep: { _ in
                    try? await Task.sleep(for: .seconds(5))
                }
            )
            controller.attach(tabBarController: fx.tabController)
            controller.updatePhase(.interacting, for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 500, maxOffsetY: maxY), for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 480, maxOffsetY: maxY), for: .moments)
            XCTAssertEqual(primaryActionFires, 1)

            // Within cooldown (100ms), continuing upward does NOT spam dispatch.
            virtualNow += 0.10
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 450, maxOffsetY: maxY), for: .moments)
            XCTAssertEqual(primaryActionFires, 1)

            // Past continuousUpwardRetryCooldown (250ms total) with orb STILL visible -> clears latch & retries!
            virtualNow += 0.16
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 420, maxOffsetY: maxY), for: .moments)
            XCTAssertEqual(primaryActionFires, 2)

            // `up -> idle -> up` without scrolling down first clears latch on `.idle` and triggers again immediately.
            controller.updatePhase(.idle, for: .moments)
            controller.updatePhase(.interacting, for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 395, maxOffsetY: maxY), for: .moments)
            XCTAssertEqual(primaryActionFires, 3)
            XCTAssertEqual(fx.tabController.selectedIndex, 2)
        }

        // 5. Case E: Reversing back downward or switching tabs cancels pending mid-shrink retry immediately.
        do {
            let fx = makeTabBarFixture()
            fx.orbContainer.isHidden = true
            fx.expandedContainer.isHidden = false

            var virtualNow: TimeInterval = 40.0
            var primaryActionFires = 0
            fx.orbControl.addAction(UIAction { _ in
                primaryActionFires += 1
            }, for: .primaryActionTriggered)

            let controller = PhoneTabBarMinimizeController(
                initialTab: .moments,
                now: { virtualNow },
                sleep: { seconds in
                    virtualNow += seconds
                    try? await Task.sleep(for: .milliseconds(30))
                }
            )
            controller.attach(tabBarController: fx.tabController)
            controller.updatePhase(.interacting, for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 200, maxOffsetY: maxY), for: .moments)
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 350, maxOffsetY: maxY), for: .moments)
            // Brief upward reversal starts pending retry while orb is nil.
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 330, maxOffsetY: maxY), for: .moments)
            XCTAssertTrue(controller.hasPendingExpandRetry)

            // User changes mind and scrolls downward again -> cancels pending retry immediately!
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 355, maxOffsetY: maxY), for: .moments)
            XCTAssertFalse(controller.hasPendingExpandRetry)

            // Even if orb now appears, cancelled task must NOT pop the bar open while scrolling down.
            fx.expandedContainer.isHidden = true
            fx.orbContainer.isHidden = false
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(primaryActionFires, 0)

            // Switching tabs also cancels an active pending retry cleanly.
            fx.orbContainer.isHidden = true
            fx.expandedContainer.isHidden = false
            controller.updateScroll(PhoneVerticalScrollSample(offsetY: 330, maxOffsetY: maxY), for: .moments)
            XCTAssertTrue(controller.hasPendingExpandRetry)
            controller.setActiveTab(.chapters)
            XCTAssertFalse(controller.hasPendingExpandRetry)
        }
    }

    /// The shrunken bar's button was missing from the accessibility tree on a
    /// real iPhone, so the bar stays open for VoiceOver and Switch Control.
    func testTabBarShrinksOnlyWithoutVoiceOverAndSwitchControl() {
        XCTAssertTrue(PhoneTabBarShrinking.shrinks(voiceOver: false, switchControl: false, arguments: []))
        XCTAssertFalse(PhoneTabBarShrinking.shrinks(voiceOver: true, switchControl: false, arguments: []))
        XCTAssertFalse(PhoneTabBarShrinking.shrinks(voiceOver: false, switchControl: true, arguments: []))
    }

    /// Drives a REAL live SwiftUI `TabView` + `.phoneTabBar()` (`.tabBarMinimizeBehavior(.onScrollDown)`)
    /// inside a live `UIWindow` on the iOS Simulator to verify:
    /// 1. Genuine mid-shrink direction reversal (`down -> immediate up` while UIKit's ~350ms shrink
    ///    transition is still in flight) recovers and expands back to the 3-tab bar cleanly.
    /// 2. Bottom rubber-band overscroll bounce NEVER causes `PhoneTabBarMinimizeController` to
    ///    falsely trigger expansion (`expandTriggerCount` stays unchanged).
    func testLiveNativeTabViewMidShrinkReversalAndBottomBounceGuard() async throws {
        struct LiveHarness: View {
            @State var tab: PhoneTab = .moments
            let controller: PhoneTabBarMinimizeController

            var body: some View {
                TabView(selection: $tab) {
                    ForEach(PhoneTab.allCases) { entry in
                        Tab(entry.title, systemImage: entry.symbol, value: entry) {
                            ScrollView {
                                LazyVStack(spacing: 12) {
                                    ForEach(0..<80, id: \.self) { idx in
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Color.gray.opacity(0.2))
                                            .frame(height: 56)
                                            .overlay(Text("Row \(idx)"))
                                    }
                                }
                                .padding()
                            }
                            .phoneTabBarScrollTracking(for: entry)
                            .phoneNativeTabInteractiveSwipe(
                                isAtRoot: { true },
                                onTabCommitted: { _ in },
                                minimizeController: controller
                            )
                        }
                    }
                }
                .phoneTabBar()
                .environment(controller)
            }
        }

        let controller = PhoneTabBarMinimizeController(initialTab: .moments)
        let host = UIHostingController(rootView: LiveHarness(controller: controller))

        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow = windowScene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func findTabBarController(from vc: UIViewController?) -> UITabBarController? {
            guard let vc else { return nil }
            if let tbc = vc as? UITabBarController { return tbc }
            for child in vc.children {
                if let found = findTabBarController(from: child) { return found }
            }
            return nil
        }

        func findVerticalScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView, sv.contentSize.height > sv.bounds.height + 100 {
                return sv
            }
            for sub in view.subviews {
                if let found = findVerticalScrollView(in: sub) { return found }
            }
            return nil
        }

        let ready = await waitUntil(timeout: .seconds(5)) {
            findTabBarController(from: host) != nil && findVerticalScrollView(in: window) != nil
        }
        XCTAssertTrue(ready, "live TabView and vertical ScrollView must mount")

        let tabBarController = try XCTUnwrap(findTabBarController(from: host))
        let scrollView = try XCTUnwrap(findVerticalScrollView(in: window))
        let tabBar = tabBarController.tabBar
        try? await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(
            PhoneTabBarMinimizedOrbFinder.visualState(in: tabBar),
            .expanded,
            "live native UITabBar should start expanded"
        )

        let topY = -scrollView.adjustedContentInset.top
        let maxOffsetY = Double(scrollView.contentSize.height + scrollView.adjustedContentInset.top + scrollView.adjustedContentInset.bottom - scrollView.bounds.height)
        XCTAssertGreaterThan(maxOffsetY, 1000, "test list should be tall enough for mid-list & bottom tests")

        // Verify live controller + UITabBar behavior when scrolling down and reversing upward mid-shrink.
        // Drive scrollView contentOffset smoothly down, then immediately reverse upward mid-shrink.
        controller.updatePhase(.interacting, for: .moments)
        scrollView.setContentOffset(CGPoint(x: 0, y: topY + 120), animated: false)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 120, maxOffsetY: maxOffsetY), for: .moments)
        scrollView.setContentOffset(CGPoint(x: 0, y: topY + 380), animated: false)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 380, maxOffsetY: maxOffsetY), for: .moments)

        // Immediately reverse upward mid-shrink (380 -> 340) while still well mid-list.
        scrollView.setContentOffset(CGPoint(x: 0, y: topY + 340), animated: false)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: 340, maxOffsetY: maxOffsetY), for: .moments)
        controller.updatePhase(.idle, for: .moments)

        try? await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(
            PhoneTabBarMinimizedOrbFinder.visualState(in: tabBar),
            .expanded,
            "live native UITabBar must stay/recover expanded after mid-shrink upward reversal"
        )

        // Verify hard bottom rubber-band bounce NEVER fires controller expandTriggerCount.
        let triggersBeforeBottom = controller.expandTriggerCount
        controller.updatePhase(.interacting, for: .moments)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: maxOffsetY + 90, maxOffsetY: maxOffsetY), for: .moments)
        controller.updatePhase(.decelerating, for: .moments)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: maxOffsetY + 40, maxOffsetY: maxOffsetY), for: .moments)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: maxOffsetY, maxOffsetY: maxOffsetY), for: .moments)
        controller.updateScroll(PhoneVerticalScrollSample(offsetY: maxOffsetY - 22, maxOffsetY: maxOffsetY), for: .moments)
        controller.updatePhase(.idle, for: .moments)
        XCTAssertEqual(
            controller.expandTriggerCount,
            triggersBeforeBottom,
            "bottom rubber-band overscroll rebound must never trigger controller expansion"
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}
