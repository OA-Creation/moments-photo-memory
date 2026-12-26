import XCTest
@testable import MomentsCore

final class ChapterSlideshowPlanTests: XCTestCase {
    func testEmptyChapterProducesEmptyPlan() {
        let plan = ChapterSlideshowPlan.build(from: [])
        XCTAssertTrue(plan.slides.isEmpty)
        XCTAssertEqual(plan.totalPhotoCount, 0)
        XCTAssertEqual(plan.totalDuration, 0)
        XCTAssertEqual(plan.scope, .highlights)
        XCTAssertEqual(plan.transitionStyle, .kenBurnsCrossfade)
    }

    func testSmallChapterKeepsAllEligiblePhotosInOrder() {
        let candidates = (1...12).map { index in
            SlideshowCandidate(id: "photo-\(index)", dayKey: "2026-04-0\((index - 1) / 4 + 1)")
        }
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        XCTAssertEqual(plan.slides.map(\.id), candidates.map(\.id))
        XCTAssertEqual(plan.totalPhotoCount, 12)
    }

    func testLargeChaptersPickBetween15And25HighlightsInChronologicalOrder() {
        for total in [30, 60, 120, 260] {
            let candidates = (0..<total).map { i in
                SlideshowCandidate(
                    id: "p-\(i)",
                    isCover: i == 3,
                    isFavorite: i % 11 == 0,
                    ownCaption: i % 13 == 0 ? "在海边吹风" : nil,
                    dayKey: "2026-05-\(String(format: "%02d", (i % 7) + 1))"
                )
            }
            let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
            XCTAssertGreaterThanOrEqual(plan.slides.count, 15, "total=\(total)")
            XCTAssertLessThanOrEqual(plan.slides.count, 25, "total=\(total)")
            XCTAssertEqual(plan.totalPhotoCount, total)

            let positions = plan.slides.compactMap { slide in
                candidates.firstIndex(where: { $0.id == slide.id })
            }
            XCTAssertEqual(positions, positions.sorted(), "highlights must preserve chronological order")
            XCTAssertTrue(plan.slides.contains { $0.id == "p-3" }, "cover must always be kept")
        }
    }

    func testHighlightsPrioritizeCoverDualMemoriesFavoritesAndCoverCandidates() {
        var candidates = (0..<80).map { i in
            SlideshowCandidate(id: "plain-\(i)", dayKey: "2026-06-0\((i / 20) + 1)")
        }
        candidates[5].isCover = true
        candidates[12].ownCaption = "夕阳把整条河都染红了"
        candidates[12].partnerCaption = "那天走得脚都酸了但很开心"
        candidates[27].ownCaption = "巷口的小咖啡馆"
        candidates[44].isFavorite = true
        candidates[44].partnerFavorite = true
        candidates[61].isCoverCandidate = true
        candidates[73].isFavorite = true

        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        let picked = Set(plan.slides.map(\.id))
        XCTAssertTrue(picked.contains("plain-5"))
        XCTAssertTrue(picked.contains("plain-12"))
        XCTAssertTrue(picked.contains("plain-27"))
        XCTAssertTrue(picked.contains("plain-44"))
        XCTAssertTrue(picked.contains("plain-61"))
        XCTAssertTrue(picked.contains("plain-73"))
    }

    func testHighlightsSpreadAcrossMultipleDays() {
        let candidates = (0..<64).map { i in
            SlideshowCandidate(
                id: "day-\(i / 8)-photo-\(i % 8)",
                dayKey: "2026-07-\(String(format: "%02d", (i / 8) + 1))"
            )
        }
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        let days = Set(plan.slides.compactMap { slide in
            candidates.first(where: { $0.id == slide.id })?.dayKey
        })
        XCTAssertEqual(days.count, 8, "every day of an 8-day trip should be represented")
    }

    func testFiltersUnmarkedScreenshotsVideosAndDeduplicatesStacks() {
        let candidates = [
            SlideshowCandidate(id: "video-1", isVideo: true),
            SlideshowCandidate(id: "shot-unmarked", isScreenshot: true),
            SlideshowCandidate(id: "shot-marked", isScreenshot: true, ownCaption: "订票凭证"),
            SlideshowCandidate(id: "burst-a", stackKey: "s1"),
            SlideshowCandidate(id: "burst-b", isFavorite: true, stackKey: "s1"),
            SlideshowCandidate(id: "normal-1"),
        ]
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        let ids = plan.slides.map(\.id)
        XCTAssertFalse(ids.contains("video-1"))
        XCTAssertFalse(ids.contains("shot-unmarked"))
        XCTAssertTrue(ids.contains("shot-marked"))
        XCTAssertTrue(ids.contains("burst-b"))
        XCTAssertFalse(ids.contains("burst-a"))
        XCTAssertTrue(ids.contains("normal-1"))

        // Fallback when chapter contains only screenshots so slideshow is never empty.
        let onlyShots = [SlideshowCandidate(id: "s1", isScreenshot: true)]
        XCTAssertEqual(ChapterSlideshowPlan.build(from: onlyShots).slides.map(\.id), ["s1"])
    }

    func testLongTripPrioritizesDualAuthorMemoriesOverUnmarkedDays() {
        var candidates: [SlideshowCandidate] = []
        for i in 0..<5 {
            candidates.append(SlideshowCandidate(
                id: "day1-mem-\(i)",
                ownCaption: "一起看日落第 \(i) 张",
                partnerCaption: "那天的风特别温柔 \(i)",
                dayKey: "2026-08-01"
            ))
        }
        for day in 2...25 {
            candidates.append(SlideshowCandidate(
                id: "day-\(day)-plain",
                dayKey: "2026-08-\(String(format: "%02d", day))"
            ))
        }
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        let picked = Set(plan.slides.map(\.id))
        for i in 0..<5 {
            XCTAssertTrue(picked.contains("day1-mem-\(i)"), "unmarked days must not evict dual-author memory \(i)")
        }
        XCTAssertGreaterThanOrEqual(plan.slides.count, 15)
        XCTAssertLessThanOrEqual(plan.slides.count, 25)
    }

    func testHighlightCountIsMonotonicAcrossChapterSizes() {
        let sizes = [10, 15, 20, 25, 26, 30, 60, 120, 260]
        var previousCount = 0
        var sawFifteen = false
        for total in sizes {
            let candidates = (0..<total).map { SlideshowCandidate(id: "p-\($0)") }
            let count = ChapterSlideshowPlan.build(from: candidates, scope: .highlights).slides.count
            XCTAssertGreaterThanOrEqual(count, previousCount, "slide count must not drop at total=\(total)")
            if count == 15 { sawFifteen = true }
            previousCount = count
        }
        XCTAssertTrue(sawFifteen, "minimumHighlights (15) must be reachable")
        XCTAssertEqual(previousCount, 25)
    }

    func testNonContiguousStackPreservesWinnerChronologicalOrderAndIgnoresEmptyStackKey() {
        let candidates = [
            SlideshowCandidate(id: "burst-a", stackKey: "s1"),
            SlideshowCandidate(id: "normal-1"),
            SlideshowCandidate(id: "burst-b", isFavorite: true, stackKey: "s1"),
            SlideshowCandidate(id: "empty-key-1", stackKey: ""),
            SlideshowCandidate(id: "empty-key-2", stackKey: "   "),
        ]
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights)
        XCTAssertEqual(plan.slides.map(\.id), ["normal-1", "burst-b", "empty-key-1", "empty-key-2"])
    }

    func testAllScopeIncludesAllEligiblePhotosWithoutCap() {
        let candidates = (0..<50).map { SlideshowCandidate(id: "p-\($0)") }
        let plan = ChapterSlideshowPlan.build(from: candidates, scope: .all)
        XCTAssertEqual(plan.scope, .all)
        XCTAssertEqual(plan.slides.count, 50)
        XCTAssertEqual(plan.totalPhotoCount, 50)
    }

    func testDwellDurationScalesMonotonicallyWithCaptionLengthAndClamps() {
        let policy = ChapterSlideshowPolicy.default
        let noCaption = ChapterSlideshowPlan.dwellDuration(ownCaption: nil, partnerCaption: nil, policy: policy)
        let blankCaption = ChapterSlideshowPlan.dwellDuration(ownCaption: "   \n ", partnerCaption: "", policy: policy)
        let shortCN = ChapterSlideshowPlan.dwellDuration(ownCaption: "鸭川晚风很温柔", partnerCaption: nil, policy: policy)
        let mediumCN = ChapterSlideshowPlan.dwellDuration(
            ownCaption: "傍晚坐在鸭川边喝热抹茶，看对岸灯一盏盏亮起来，风有点凉但是刚刚好。",
            partnerCaption: nil,
            policy: policy
        )
        let dualCN = ChapterSlideshowPlan.dwellDuration(
            ownCaption: "傍晚坐在鸭川边喝热抹茶。",
            partnerCaption: "你说下次冬天还要再来这里坐一会儿。",
            policy: policy
        )
        let shortEN = ChapterSlideshowPlan.dwellDuration(ownCaption: "Sunset by the river", partnerCaption: nil, policy: policy)
        let longEN = ChapterSlideshowPlan.dwellDuration(
            ownCaption: "We walked along the river until the lanterns came on and stopped at the tiny tea shop near the bridge.",
            partnerCaption: nil,
            policy: policy
        )
        let huge = ChapterSlideshowPlan.dwellDuration(
            ownCaption: String(repeating: "很长很长的回忆文字", count: 40),
            partnerCaption: String(repeating: "另一段很长的回忆", count: 40),
            policy: policy
        )

        XCTAssertEqual(noCaption, policy.baseDwellNoCaption, accuracy: 0.001)
        XCTAssertEqual(blankCaption, noCaption, accuracy: 0.001)
        XCTAssertGreaterThan(shortCN, noCaption)
        XCTAssertGreaterThan(mediumCN, shortCN)
        XCTAssertGreaterThan(dualCN, shortCN)
        XCTAssertGreaterThan(shortEN, noCaption)
        XCTAssertGreaterThan(longEN, shortEN)
        XCTAssertEqual(huge, policy.maximumDwell, accuracy: 0.001)
    }

    func testReduceMotionSwitchesToCrossfadeOnly() {
        let items = [SlideshowCandidate(id: "a")]
        XCTAssertEqual(ChapterSlideshowPlan.build(from: items, reduceMotion: false).transitionStyle, .kenBurnsCrossfade)
        XCTAssertEqual(ChapterSlideshowPlan.build(from: items, reduceMotion: true).transitionStyle, .crossfadeOnly)
    }

    func testMusicCatalogDefinesThreeCC0ReleaseAssetsAndDefaults() {
        XCTAssertEqual(SlideshowTrack.musicTracks, [.lightPiano, .acousticGuitar, .gentleRain])
        XCTAssertEqual(SlideshowMusicCatalog.assets.count, 3)
        XCTAssertNil(SlideshowMusicCatalog.asset(for: .none))
        XCTAssertTrue(SlideshowMusicCatalog.macPlaysByDefault)
        XCTAssertTrue(SlideshowMusicCatalog.iOSFollowsSilentSwitch)
        XCTAssertEqual(SlideshowMusicCatalog.defaultTrack, .acousticGuitar)

        let fileNames = Set(SlideshowMusicCatalog.assets.map(\.fileName))
        XCTAssertEqual(fileNames.count, 3)

        let expectedHashes: [SlideshowTrack: String] = [
            .lightPiano: "14c618cb731dec9d1c4ee30486f1558b168c2ef0bf9a5c1ce2db558fc44fde86",
            .acousticGuitar: "e8002496503c5caaa3577f12da439c81d3fb0468548fd541980d0e654b875f13",
            .gentleRain: "e630e47f7bf1d653c8f6b98ed1a278e10f188e5e955b937c0fd2d092e558b1a1",
        ]
        for track in SlideshowTrack.musicTracks {
            let asset = SlideshowMusicCatalog.asset(for: track)
            XCTAssertNotNil(asset)
            XCTAssertEqual(asset?.sha256, expectedHashes[track])
            XCTAssertEqual(asset?.sha256.count, 64)
            XCTAssertTrue(
                asset?.remoteURL.absoluteString.hasPrefix("https://github.com/OA-Creation/moments-photo-memory/releases/download/") == true
            )
            XCTAssertFalse(SlideshowMusicCatalog.localizationKey(for: track).isEmpty)
        }
        XCTAssertEqual(SlideshowMusicCatalog.localizationKey(for: .none), "Off")
    }
}
