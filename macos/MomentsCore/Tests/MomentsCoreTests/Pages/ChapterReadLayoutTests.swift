import Foundation
import XCTest
@testable import MomentsCore

final class ChapterReadLayoutTests: XCTestCase {
    func testCoverHeightClampsToApprovedBounds() {
        XCTAssertEqual(ChapterReadCoverMetrics.height(forScreenHeight: 852), 341)
        XCTAssertEqual(ChapterReadCoverMetrics.height(forScreenHeight: 1200), 360)
        XCTAssertEqual(ChapterReadCoverMetrics.height(forScreenHeight: 400), 200)
        XCTAssertEqual(ChapterReadCoverMetrics.height(forScreenHeight: 0), ChapterReadCoverMetrics.fallbackHeight)
        XCTAssertEqual(ChapterReadCoverMetrics.height(forScreenHeight: .nan), ChapterReadCoverMetrics.fallbackHeight)
    }

    func testParallaxMovesOnlyWhenScrollingUpAndMotionAllowed() {
        XCTAssertEqual(ChapterReadCoverMetrics.parallaxOffset(minY: -100, reduceMotion: false), 30, accuracy: 0.001)
        XCTAssertEqual(ChapterReadCoverMetrics.parallaxOffset(minY: 0, reduceMotion: false), 0)
        XCTAssertEqual(ChapterReadCoverMetrics.parallaxOffset(minY: 40, reduceMotion: false), 0)
        XCTAssertEqual(ChapterReadCoverMetrics.parallaxOffset(minY: -100, reduceMotion: true), 0)
    }

    func testHeaderCollapsesOnceCoverBottomPassesTopBar() {
        XCTAssertFalse(ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: 320, safeTop: 59))
        XCTAssertFalse(ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: 112, safeTop: 59, barHeight: 52))
        XCTAssertTrue(ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: 111, safeTop: 59, barHeight: 52))
        XCTAssertTrue(ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: -20, safeTop: 59, barHeight: 52))
    }

    func testDayBlocksFeaturePhotosWithMemoriesAndPairPlainPhotos() {
        let photos: [ChapterReadPhotoInput] = [
            ChapterReadPhotoInput(id: "p1", hasOwnMemory: true),
            ChapterReadPhotoInput(id: "p2"),
            ChapterReadPhotoInput(id: "p3"),
            ChapterReadPhotoInput(id: "p4", hasPartnerMemory: true),
            ChapterReadPhotoInput(id: "p5"),
        ]
        let blocks: [ChapterReadDayBlock] = ChapterReadDayBlock.arrange(photos)
        XCTAssertEqual(blocks, [
            .featured(photoID: "p1"),
            .pair(firstID: "p2", secondID: "p3"),
            .featured(photoID: "p4"),
            .pair(firstID: "p5", secondID: nil),
        ])
    }

    func testDayBlocksLeadWithFirstPhotoWhenNoneHaveMemories() {
        let photos: [ChapterReadPhotoInput] = [
            ChapterReadPhotoInput(id: "p1"),
            ChapterReadPhotoInput(id: "p2"),
            ChapterReadPhotoInput(id: "p3"),
        ]
        XCTAssertEqual(ChapterReadDayBlock.arrange(photos), [
            .featured(photoID: "p1"),
            .pair(firstID: "p2", secondID: "p3"),
        ])
        XCTAssertEqual(ChapterReadDayBlock.arrange([]), [])
    }

    func testFilterMatchesAndCountsActiveCriteria() {
        let writtenFav = ChapterReadPhotoInput(id: "a", dayKey: "2000-02-01", placeName: "Arashiyama", isFavorite: true, hasOwnMemory: true)
        let unwritten = ChapterReadPhotoInput(id: "b", dayKey: "2000-02-01", placeName: "Arashiyama", isFavorite: false)
        let partnerOnly = ChapterReadPhotoInput(id: "c", dayKey: "2000-02-02", placeName: "Kamo River", isFavorite: true, hasPartnerMemory: true)
        let all: [ChapterReadPhotoInput] = [writtenFav, unwritten, partnerOnly]

        var filter = ChapterReadFilter()
        XCTAssertTrue(filter.isEmpty)
        XCTAssertEqual(filter.activeCount, 0)
        XCTAssertEqual(filter.matchingIDs(in: all), ["a", "b", "c"])

        filter.memory = .notWrittenYet
        XCTAssertEqual(filter.activeCount, 1)
        XCTAssertEqual(filter.matchingIDs(in: all), ["b"])

        filter.memory = .written
        filter.favoritesOnly = true
        XCTAssertEqual(filter.activeCount, 2)
        XCTAssertEqual(filter.matchingIDs(in: all), ["a", "c"])

        filter.dayKey = "2000-02-01"
        filter.placeName = "Arashiyama"
        XCTAssertEqual(filter.activeCount, 4)
        XCTAssertEqual(filter.matchingIDs(in: all), ["a"])
    }

    func testWritersDotLogic() {
        XCTAssertNil(ChapterReadWriters.from(hasOwn: false, hasPartner: false))
        XCTAssertEqual(ChapterReadWriters.from(hasOwn: true, hasPartner: false), .me)
        XCTAssertEqual(ChapterReadWriters.from(hasOwn: false, hasPartner: true), .partner)
        XCTAssertEqual(ChapterReadWriters.from(hasOwn: true, hasPartner: true), .both)
    }

    func testActiveScrolledDayTracksDayAtReadingThreshold() {
        let day1 = Date(timeIntervalSince1970: 949_363_200)
        let day2 = Date(timeIntervalSince1970: 949_449_600)
        let day3 = Date(timeIntervalSince1970: 949_536_000)

        let topOfPage: [ChapterReadDayPosition] = [
            ChapterReadDayPosition(dayID: "d1", dayKey: "2000-02-01", date: day1, minY: 400),
            ChapterReadDayPosition(dayID: "d2", dayKey: "2000-02-02", date: day2, minY: 920),
        ]
        XCTAssertEqual(ChapterReadDayPosition.activeDay(in: topOfPage, thresholdY: 180)?.dayID, "d1")

        let midScroll: [ChapterReadDayPosition] = [
            ChapterReadDayPosition(dayID: "d1", dayKey: "2000-02-01", date: day1, minY: -350),
            ChapterReadDayPosition(dayID: "d2", dayKey: "2000-02-02", date: day2, minY: 120),
            ChapterReadDayPosition(dayID: "d3", dayKey: "2000-02-03", date: day3, minY: 640),
        ]
        XCTAssertEqual(ChapterReadDayPosition.activeDay(in: midScroll, thresholdY: 180)?.dayID, "d2")

        XCTAssertNil(ChapterReadDayPosition.activeDay(in: [], thresholdY: 180))
    }

    func testDayPlaceSummaryAndDotJoin() {
        XCTAssertEqual(
            ChapterReadFormatting.dayPlaceSummary(from: [nil, "  ", "Arashiyama", "Arashiyama", "Kamo River", "Gion"]),
            "Arashiyama · Kamo River"
        )
        XCTAssertNil(ChapterReadFormatting.dayPlaceSummary(from: [nil, ""]))
        XCTAssertEqual(ChapterReadFormatting.dotJoin(["Nov 27 – Dec 1", "", "5 days", "86 photos"]), "Nov 27 – Dec 1 · 5 days · 86 photos")
    }

    func testChapterReadFilterSupportsMultiPersonSelection() {
        let photos = [
            ChapterReadPhotoInput(id: "p1", personIDs: ["alex"]),
            ChapterReadPhotoInput(id: "p2", personIDs: ["alex", "sam"]),
            ChapterReadPhotoInput(id: "p3", personIDs: ["sam"]),
        ]
        var filter = ChapterReadFilter(personIDs: ["alex", "sam"])
        XCTAssertEqual(filter.activeCount, 1)
        XCTAssertEqual(filter.matchingIDs(in: photos), ["p2"])

        filter.personIDs = ["sam"]
        XCTAssertEqual(filter.matchingIDs(in: photos), ["p2", "p3"])
    }

    func testFilterSupportsPartnerWroteAndBothWroteMatchingMacSemantics() {
        let none = ChapterReadPhotoInput(id: "none", dayKey: "2000-02-01", placeName: "Kyoto")
        let ownOnly = ChapterReadPhotoInput(id: "own", dayKey: "2000-02-01", placeName: "Kyoto", isFavorite: true, hasOwnMemory: true)
        let partnerOnly = ChapterReadPhotoInput(id: "partner", dayKey: "2000-02-01", placeName: "Kyoto", isFavorite: true, hasPartnerMemory: true)
        let both = ChapterReadPhotoInput(id: "both", dayKey: "2000-02-02", placeName: "Osaka", isFavorite: true, hasOwnMemory: true, hasPartnerMemory: true)
        let all: [ChapterReadPhotoInput] = [none, ownOnly, partnerOnly, both]

        XCTAssertEqual(ChapterReadFilter(memory: .all).matchingIDs(in: all), ["none", "own", "partner", "both"])
        XCTAssertEqual(ChapterReadFilter(memory: .written).matchingIDs(in: all), ["own", "partner", "both"])
        XCTAssertEqual(ChapterReadFilter(memory: .notWrittenYet).matchingIDs(in: all), ["none"])

        var partnerFilter = ChapterReadFilter(memory: .partnerWrote)
        XCTAssertFalse(partnerFilter.isEmpty)
        XCTAssertEqual(partnerFilter.activeCount, 1)
        XCTAssertEqual(partnerFilter.matchingIDs(in: all), ["partner"])

        var bothFilter = ChapterReadFilter(memory: .bothWrote)
        XCTAssertFalse(bothFilter.isEmpty)
        XCTAssertEqual(bothFilter.activeCount, 1)
        XCTAssertEqual(bothFilter.matchingIDs(in: all), ["both"])

        // Combines cleanly with other dimensions and resets via clear().
        bothFilter.placeName = "Kyoto"
        XCTAssertEqual(bothFilter.activeCount, 2)
        XCTAssertEqual(bothFilter.matchingIDs(in: all), [])
        bothFilter.placeName = "Osaka"
        XCTAssertEqual(bothFilter.matchingIDs(in: all), ["both"])

        partnerFilter.clear()
        XCTAssertTrue(partnerFilter.isEmpty)
        XCTAssertEqual(partnerFilter.memory, .all)
    }

    func testMemoryModeMatchesWritersDirectly() {
        XCTAssertTrue(ChapterReadFilter.MemoryMode.all.matches(writers: nil))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.all.matches(writers: .me))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.all.matches(writers: .partner))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.all.matches(writers: .both))

        XCTAssertFalse(ChapterReadFilter.MemoryMode.written.matches(writers: nil))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.written.matches(writers: .me))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.written.matches(writers: .partner))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.written.matches(writers: .both))

        XCTAssertTrue(ChapterReadFilter.MemoryMode.notWrittenYet.matches(writers: nil))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.notWrittenYet.matches(writers: .me))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.notWrittenYet.matches(writers: .partner))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.notWrittenYet.matches(writers: .both))

        XCTAssertFalse(ChapterReadFilter.MemoryMode.partnerWrote.matches(writers: nil))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.partnerWrote.matches(writers: .me))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.partnerWrote.matches(writers: .partner))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.partnerWrote.matches(writers: .both))

        XCTAssertFalse(ChapterReadFilter.MemoryMode.bothWrote.matches(writers: nil))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.bothWrote.matches(writers: .me))
        XCTAssertFalse(ChapterReadFilter.MemoryMode.bothWrote.matches(writers: .partner))
        XCTAssertTrue(ChapterReadFilter.MemoryMode.bothWrote.matches(writers: .both))
    }
}
