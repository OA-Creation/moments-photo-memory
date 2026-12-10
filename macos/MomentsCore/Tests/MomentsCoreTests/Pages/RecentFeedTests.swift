import Foundation
import XCTest
@testable import MomentsCore

/// Rules for the iPhone Recent tab in stage 1 (mock-up A2): partner update
/// selection, chapter folding, unread marks, "Not written yet" strip,
/// timestamp style classification, and newly arrived partner memory detection.
final class RecentFeedTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_764_500_000)

    func testFiltersOutOwnWritesBlankTextAndDuplicates() {
        let activities: [RecentActivityInput] = [
            activity(id: "own-1", kind: .memory, isOwn: true, text: "My own memory", offset: 300),
            activity(id: "own-2", kind: .comment, isOwn: true, text: "My own reply", offset: 250),
            activity(id: "blank-1", kind: .memory, isOwn: false, text: "   \n\t  ", offset: 200),
            activity(id: "partner-1", kind: .memory, isOwn: false, text: "\n  First line.\nSecond line.", offset: 100),
            activity(id: "partner-1", kind: .memory, isOwn: false, text: "Duplicate copy", offset: 100),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: activities, chapters: [])
        XCTAssertEqual(feed.updates.count, 1)
        guard case .single(let row) = feed.updates.first else {
            return XCTFail("expected a single row")
        }
        XCTAssertEqual(row.id, "partner-1")
        XCTAssertEqual(row.preview, "First line.")
        XCTAssertTrue(row.isUnread)
    }

    func testUpToThreePartnerItemsStayIndividualNewestFirst() {
        let activities: [RecentActivityInput] = [
            activity(id: "m1", kind: .memory, chapterID: "c1", text: "Oldest memory", offset: 100),
            activity(id: "c1", kind: .comment, chapterID: "c2", text: "Middle reply", offset: 200),
            activity(id: "m2", kind: .memory, chapterID: "c3", text: "Newest memory", offset: 300),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: activities, chapters: [])
        XCTAssertEqual(feed.updates.count, 3)
        XCTAssertEqual(feed.updates.map(\.itemIDs), [["m2"], ["c1"], ["m1"]])
        for row in feed.updates {
            if case .chapterSummary = row {
                XCTFail("3 or fewer items should never fold into a chapter summary")
            }
        }
    }

    func testMoreThanThreeItemsKeepTwoLeadRowsAndFoldRemainingByChapter() {
        let activities: [RecentActivityInput] = [
            activity(id: "m1", kind: .memory, chapterID: "kyoto", chapterName: "Kyoto", photoID: "p1", text: "Line 1", offset: 600),
            activity(id: "c1", kind: .comment, chapterID: "kyoto", chapterName: "Kyoto", photoID: "p2", text: "Line 2", offset: 500),
            activity(id: "m2", kind: .memory, chapterID: "kyoto", chapterName: "Kyoto", photoID: "p3", text: "Line 3", offset: 400),
            activity(id: "c2", kind: .reply, chapterID: "kyoto", chapterName: "Kyoto", photoID: "p4", text: "Line 4", offset: 300),
            activity(id: "m3", kind: .memory, chapterID: "kyoto", chapterName: "Kyoto", photoID: "p5", text: "Line 5", offset: 200),
            activity(id: "m4", kind: .memory, chapterID: "osaka", chapterName: "Osaka", photoID: "p6", text: "Line 6", offset: 100),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: activities, chapters: [])
        XCTAssertEqual(feed.updates.count, 3)

        guard case .single(let first) = feed.updates[0],
              case .single(let second) = feed.updates[1],
              case .chapterSummary(let third) = feed.updates[2] else {
            return XCTFail("expected two single rows followed by one chapter summary")
        }
        XCTAssertEqual(first.id, "m1")
        XCTAssertEqual(second.id, "c1")
        XCTAssertEqual(third.chapterID, "kyoto")
        XCTAssertEqual(third.chapterName, "Kyoto")
        XCTAssertEqual(third.photoID, "p3")
        XCTAssertEqual(third.count, 3)
        XCTAssertEqual(third.itemIDs, ["m2", "c2", "m3"])
        XCTAssertEqual(third.date, baseDate.addingTimeInterval(400))
    }

    func testSingleRemainingItemInAChapterStaysIndividualInsteadOfSummary() {
        let activities: [RecentActivityInput] = [
            activity(id: "m1", kind: .memory, chapterID: "c1", text: "First", offset: 400),
            activity(id: "m2", kind: .memory, chapterID: "c1", text: "Second", offset: 300),
            activity(id: "m3", kind: .memory, chapterID: "c2", text: "Third alone in c2", offset: 200),
            activity(id: "m4", kind: .memory, chapterID: "c3", text: "Fourth in c3", offset: 100),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: activities, chapters: [], maxUpdateRows: 3, individualLead: 2)
        XCTAssertEqual(feed.updates.count, 3)
        guard case .single(let third) = feed.updates[2] else {
            return XCTFail("a chapter with only 1 remaining entry should stay a single row")
        }
        XCTAssertEqual(third.id, "m3")
        XCTAssertEqual(third.preview, "Third alone in c2")
    }

    func testSortDateOrdersEntriesWithoutWrittenAtAndLeavesDisplayedDateNil() {
        let activities: [RecentActivityInput] = [
            RecentActivityInput(
                id: "m-old",
                kind: .memory,
                isOwn: false,
                chapterID: "c1",
                chapterName: "Trip A",
                photoID: "p1",
                memoryID: "m-old",
                text: "Older photo memory",
                writtenAt: nil,
                sortDate: baseDate.addingTimeInterval(100)
            ),
            RecentActivityInput(
                id: "m-new",
                kind: .memory,
                isOwn: false,
                chapterID: "c2",
                chapterName: "Trip B",
                photoID: "p2",
                memoryID: "m-new",
                text: "Newer photo memory",
                writtenAt: nil,
                sortDate: baseDate.addingTimeInterval(200)
            ),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: activities, chapters: [])
        XCTAssertEqual(feed.updates.map(\.itemIDs), [["m-new"], ["m-old"]])
        XCTAssertNil(feed.updates[0].date, "fallback sortDate must never be shown as a written timestamp")
        XCTAssertNil(feed.updates[1].date)
    }

    func testReadIDsAndReadBeforeClearUnreadMarks() {
        let activities: [RecentActivityInput] = [
            activity(id: "m1", kind: .memory, chapterID: "c1", text: "Unread newest", offset: 500),
            activity(id: "m2", kind: .comment, chapterID: "c1", text: "Read by tap", offset: 400),
            activity(id: "m3", kind: .memory, chapterID: "c2", text: "Old item 1", offset: 200),
            activity(id: "m4", kind: .memory, chapterID: "c2", text: "Old item 2", offset: 100),
        ]

        let feed: RecentFeed = RecentFeed.build(
            activities: activities,
            chapters: [],
            readIDs: ["m2"],
            readBefore: baseDate.addingTimeInterval(300)
        )
        XCTAssertEqual(feed.updates.count, 3)
        XCTAssertTrue(feed.updates[0].isUnread)
        XCTAssertFalse(feed.updates[1].isUnread)
        XCTAssertFalse(feed.updates[2].isUnread)
    }

    func testUnwrittenStripCountsUnwrittenPhotosPicksFirstUnwrittenAndSkipsCompleteChapters() {
        let chapters: [RecentChapterInput] = [
            RecentChapterInput(
                chapterID: "done",
                chapterName: "All written",
                photos: [
                    RecentPhotoInput(id: "p1", hasWrittenMemory: true),
                    RecentPhotoInput(id: "p2", hasWrittenMemory: true),
                ]
            ),
            RecentChapterInput(
                chapterID: "kyoto",
                chapterName: "Kyoto",
                photos: [
                    RecentPhotoInput(id: "p3", hasWrittenMemory: true),
                    RecentPhotoInput(id: "p4", hasWrittenMemory: false),
                    RecentPhotoInput(id: "p5", hasWrittenMemory: false),
                ]
            ),
            RecentChapterInput(
                chapterID: "empty",
                chapterName: "No photos",
                photos: []
            ),
            RecentChapterInput(
                chapterID: "birthday",
                chapterName: "Birthday",
                photos: [
                    RecentPhotoInput(id: "p6", hasWrittenMemory: false),
                ]
            ),
        ]

        let feed: RecentFeed = RecentFeed.build(activities: [], chapters: chapters)
        XCTAssertEqual(feed.unwritten, [
            RecentUnwrittenChapter(chapterID: "kyoto", chapterName: "Kyoto", photoID: "p4", unwrittenCount: 2),
            RecentUnwrittenChapter(chapterID: "birthday", chapterName: "Birthday", photoID: "p6", unwrittenCount: 1),
        ])
        XCTAssertFalse(feed.isEmpty)
    }

    func testPartnerArrivalDetectsOnlyNewPartnerMemories() {
        let initial: [RecentActivityInput] = [
            activity(id: "m1", kind: .memory, isOwn: false, chapterID: "c1", photoID: "p1", text: "Already here", offset: 100),
        ]
        XCTAssertNil(
            RecentFeed.detectNewPartnerMemories(previousIDs: nil, current: initial),
            "initial launch baseline must never trigger the arrival banner"
        )

        let baseline: Set<String> = RecentFeed.partnerMemoryIDs(in: initial)
        XCTAssertEqual(baseline, ["m1"])

        let withOwnAndComment: [RecentActivityInput] = initial + [
            activity(id: "own-1", kind: .memory, isOwn: true, chapterID: "c1", photoID: "p2", text: "My memory", offset: 200),
            activity(id: "comment-1", kind: .comment, isOwn: false, chapterID: "c1", photoID: "p2", text: "A reply", offset: 210),
        ]
        XCTAssertNil(
            RecentFeed.detectNewPartnerMemories(previousIDs: baseline, current: withOwnAndComment),
            "own memories and comments do not trigger the new-memories toast"
        )

        let withTwoNew: [RecentActivityInput] = withOwnAndComment + [
            activity(id: "m2", kind: .memory, isOwn: false, chapterID: "c1", photoID: "p3", text: "First new", offset: 300),
            activity(id: "m3", kind: .memory, isOwn: false, chapterID: "c2", photoID: "p4", text: "Second newer", offset: 400),
        ]
        let arrival: RecentPartnerArrival? = RecentFeed.detectNewPartnerMemories(previousIDs: baseline, current: withTwoNew)
        XCTAssertEqual(arrival, RecentPartnerArrival(count: 2, photoID: "p4", memoryID: "m3", chapterID: "c2"))
    }

    func testTimestampStyleCoversRecentYesterdaySameYearAndPriorYear() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
        }

        let now: Date = try makeDate(2026, 12, 3, 14, 0)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2026, 12, 3, 12, 0), relativeTo: now, calendar: calendar), .relative)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2026, 12, 3, 1, 0), relativeTo: now, calendar: calendar), .relative)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2026, 12, 2, 18, 0), relativeTo: now, calendar: calendar), .yesterday)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2026, 11, 30, 10, 0), relativeTo: now, calendar: calendar), .monthDay)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2025, 12, 30, 10, 0), relativeTo: now, calendar: calendar), .yearMonthDay)

        // Two hours ago across midnight still formats as relative ("2 hours ago").
        let earlyMorning: Date = try makeDate(2026, 12, 3, 1, 0)
        XCTAssertEqual(RecentFeed.timestampStyle(for: try makeDate(2026, 12, 2, 23, 0), relativeTo: earlyMorning, calendar: calendar), .relative)
    }

    // MARK: - Helpers

    private func activity(
        id: String,
        kind: RecentActivityKind,
        isOwn: Bool = false,
        chapterID: String = "chapter-1",
        chapterName: String = "Chapter 1",
        photoID: String = "photo-1",
        memoryID: String? = nil,
        text: String,
        offset: TimeInterval
    ) -> RecentActivityInput {
        RecentActivityInput(
            id: id,
            kind: kind,
            isOwn: isOwn,
            chapterID: chapterID,
            chapterName: chapterName,
            photoID: photoID,
            memoryID: memoryID ?? id,
            text: text,
            writtenAt: baseDate.addingTimeInterval(offset),
            sortDate: baseDate.addingTimeInterval(offset)
        )
    }
}
