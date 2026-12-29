import Foundation
import XCTest
@testable import MomentsCore

/// Tests for Item 85 Package P7 in `MomentsCore`:
/// - `C-01`: Pure deterministic "On This Day" card selection (zero notifications,
///   strict memory-or-favorite filter, ±1 day fallback, `yyyy-MM-dd` dismiss key)
/// - `A-11`/`A-15`: Cross-device unread partner activity summary & monotonic read merge
/// - `A-16`: `SyncMerger` conflict & restore revision classification for
///   `CollectionMemory`, `PhotoNote`, and `PlaceNote`
final class RecentFeedOnThisDayP7Tests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeUTCDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    // MARK: - C-01: On This Day

    func testOnThisDayRejectsUnwrittenClutterScreenshotsAndSameOrFutureYears() {
        let now = makeUTCDate(2026, 6, 15)
        let candidates: [OnThisDayCandidate] = [
            // Same year (2026): must never match even with memory & favorite.
            OnThisDayCandidate(
                photoID: "same-year",
                captureDate: makeUTCDate(2026, 6, 15, 9),
                memoryText: "Today's memory",
                isFavorite: true
            ),
            // Future year (2027): must never match.
            OnThisDayCandidate(
                photoID: "future-year",
                captureDate: makeUTCDate(2027, 6, 15, 9),
                memoryText: "Future clock skew",
                isFavorite: true
            ),
            // Past year unwritten non-favorite clutter: must never match.
            OnThisDayCandidate(
                photoID: "clutter-unwritten",
                captureDate: makeUTCDate(2024, 6, 15, 10),
                memoryText: "   \n  ",
                isFavorite: false
            ),
            // Past year screenshot even if favorited and written: must never match.
            OnThisDayCandidate(
                photoID: "screenshot-past",
                captureDate: makeUTCDate(2024, 6, 15, 11),
                memoryText: "Boarding pass",
                isFavorite: true,
                isScreenshot: true
            ),
        ]

        XCTAssertNil(
            RecentFeed.selectOnThisDay(candidates: candidates, now: now, calendar: utcCalendar),
            "On This Day must return nil when only clutter, screenshots, or non-past years exist"
        )
    }

    func testOnThisDayRanksMemoryPlusFavoriteAboveMemoryAboveFavoriteDeterministically() {
        let now = makeUTCDate(2026, 10, 4)
        let favOnly = OnThisDayCandidate(
            photoID: "p-fav",
            chapterID: "c1",
            chapterName: "Autumn Trip",
            captureDate: makeUTCDate(2025, 10, 4, 15),
            memoryText: nil,
            isFavorite: true
        )
        let memoryOnly = OnThisDayCandidate(
            photoID: "p-mem",
            chapterID: "c2",
            chapterName: "Coast Walk",
            captureDate: makeUTCDate(2023, 10, 4, 15),
            memoryText: "\nFirst line of memory\nSecond line",
            isFavorite: false
        )
        let memoryAndFav = OnThisDayCandidate(
            photoID: "p-both",
            chapterID: "c3",
            chapterName: "Harbor",
            captureDate: makeUTCDate(2022, 10, 4, 15),
            memoryText: "Sunset by the pier",
            isFavorite: true
        )

        let card = RecentFeed.selectOnThisDay(
            candidates: [favOnly, memoryOnly, memoryAndFav],
            now: now,
            calendar: utcCalendar
        )
        XCTAssertEqual(card?.photoID, "p-both")
        XCTAssertEqual(card?.year, 2022)
        XCTAssertEqual(card?.yearsAgo, 4)
        XCTAssertEqual(card?.memoryPreview, "Sunset by the pier")
        XCTAssertEqual(card?.isExactDayMatch, true)
        XCTAssertEqual(card?.matchCount, 3)
        XCTAssertEqual(card?.dismissKey, "2026-10-04")

        // Without memoryAndFav, memoryOnly beats favOnly.
        let second = RecentFeed.selectOnThisDay(
            candidates: [favOnly, memoryOnly],
            now: now,
            calendar: utcCalendar
        )
        XCTAssertEqual(second?.photoID, "p-mem")
        XCTAssertEqual(second?.memoryPreview, "First line of memory")
        XCTAssertEqual(second?.yearsAgo, 3)

        // Favorite-only still qualifies when no written memories exist.
        let third = RecentFeed.selectOnThisDay(
            candidates: [favOnly],
            now: now,
            calendar: utcCalendar
        )
        XCTAssertEqual(third?.photoID, "p-fav")
        XCTAssertNil(third?.memoryPreview)
        XCTAssertEqual(third?.isFavorite, true)
    }

    func testOnThisDayAdjacentDayFallbackRunsOnlyWhenExactDayHasZeroHitsAndHandlesYearBoundary() {
        // Jan 1, 2026 -> adjacent days are Dec 31 and Jan 2.
        let newYearsDay = makeUTCDate(2026, 1, 1)
        let dec31Past = OnThisDayCandidate(
            photoID: "p-dec31",
            chapterID: "c-nye",
            chapterName: "New Year Eve",
            captureDate: makeUTCDate(2024, 12, 31, 23),
            memoryText: "Fireworks at midnight",
            isFavorite: true
        )

        let fallbackCard = RecentFeed.selectOnThisDay(
            candidates: [dec31Past],
            now: newYearsDay,
            calendar: utcCalendar,
            allowAdjacentDayFallback: true
        )
        XCTAssertEqual(fallbackCard?.photoID, "p-dec31")
        XCTAssertEqual(fallbackCard?.isExactDayMatch, false)
        XCTAssertEqual(fallbackCard?.yearsAgo, 2)

        // Disabled fallback returns nil.
        XCTAssertNil(
            RecentFeed.selectOnThisDay(
                candidates: [dec31Past],
                now: newYearsDay,
                calendar: utcCalendar,
                allowAdjacentDayFallback: false
            )
        )

        // Exact day match always beats adjacent day even if adjacent has higher score.
        let exactFavorite = OnThisDayCandidate(
            photoID: "p-jan1",
            captureDate: makeUTCDate(2023, 1, 1, 10),
            memoryText: nil,
            isFavorite: true
        )
        let exactCard = RecentFeed.selectOnThisDay(
            candidates: [dec31Past, exactFavorite],
            now: newYearsDay,
            calendar: utcCalendar
        )
        XCTAssertEqual(exactCard?.photoID, "p-jan1")
        XCTAssertEqual(exactCard?.isExactDayMatch, true)
        XCTAssertEqual(exactCard?.matchCount, 1)
    }

    func testOnThisDayUsesLocalDayKeyAndDismissKeyHidesForCurrentYearOnly() {
        let now2026 = makeUTCDate(2026, 8, 20)
        let now2027 = makeUTCDate(2027, 8, 20)
        // UTC timestamp is Aug 19 22:00, but localDayKey is Aug 20 (e.g. UTC+8 morning).
        let tzCandidate = OnThisDayCandidate(
            photoID: "p-tz",
            captureDate: makeUTCDate(2024, 8, 19, 22),
            localDayKey: "2024-08-20",
            memoryText: "Morning tea",
            isFavorite: false
        )

        let shown = RecentFeed.selectOnThisDay(
            candidates: [tzCandidate],
            now: now2026,
            calendar: utcCalendar
        )
        XCTAssertEqual(shown?.photoID, "p-tz")
        XCTAssertEqual(shown?.dismissKey, "2026-08-20")

        // Clicking × stores "2026-08-20" -> hidden in 2026, fresh again in 2027.
        let dismissed: Set<String> = ["2026-08-20"]
        XCTAssertNil(
            RecentFeed.selectOnThisDay(
                candidates: [tzCandidate],
                now: now2026,
                calendar: utcCalendar,
                dismissedKeys: dismissed
            )
        )
        let nextYear = RecentFeed.selectOnThisDay(
            candidates: [tzCandidate],
            now: now2027,
            calendar: utcCalendar,
            dismissedKeys: dismissed
        )
        XCTAssertEqual(nextYear?.photoID, "p-tz")
        XCTAssertEqual(nextYear?.yearsAgo, 3)
        XCTAssertEqual(nextYear?.dismissKey, "2027-08-20")
    }

    // MARK: - A-11 / A-15: Unread Summary & Synced Read State

    func testUnreadSummaryReturnsFullUncappedUnreadListConsistentWithSyncedReadIDs() {
        let t0 = Date(timeIntervalSince1970: 1_764_500_000)
        let activities: [RecentActivityInput] = [
            RecentActivityInput(id: "own-1", kind: .memory, isOwn: true, chapterID: "c1", chapterName: "Trip", photoID: "p1", memoryID: "own-1", text: "Mine", writtenAt: t0.addingTimeInterval(600)),
            RecentActivityInput(id: "p-1", kind: .memory, isOwn: false, chapterID: "c1", chapterName: "Trip", photoID: "p1", memoryID: "p-1", text: "Partner 1", writtenAt: t0.addingTimeInterval(500)),
            RecentActivityInput(id: "p-2", kind: .comment, isOwn: false, chapterID: "c1", chapterName: "Trip", photoID: "p2", memoryID: "m2", text: "Partner 2", writtenAt: t0.addingTimeInterval(400)),
            RecentActivityInput(id: "p-3", kind: .reply, isOwn: false, chapterID: "c2", chapterName: "Coast", photoID: "p3", memoryID: "m3", text: "Partner 3", writtenAt: t0.addingTimeInterval(300)),
            RecentActivityInput(id: "p-4", kind: .memory, isOwn: false, chapterID: "c2", chapterName: "Coast", photoID: "p4", memoryID: "p-4", text: "Partner 4", writtenAt: t0.addingTimeInterval(200)),
            RecentActivityInput(id: "p-5", kind: .memory, isOwn: false, chapterID: "c3", chapterName: "Hills", photoID: "p5", memoryID: "p-5", text: "Partner 5", writtenAt: t0.addingTimeInterval(100)),
        ]

        let mergedRead = RecentFeed.mergedReadIDs(local: ["p-2"], synced: ["p-4"])
        XCTAssertEqual(mergedRead, ["p-2", "p-4"])

        let summary = RecentFeed.unreadSummary(
            activities: activities,
            readIDs: mergedRead,
            readBefore: t0.addingTimeInterval(150)
        )
        // p-1 and p-3 are unread; p-2 and p-4 are in mergedRead; p-5 is older than readBefore; own-1 is own.
        XCTAssertTrue(summary.hasUnread)
        XCTAssertEqual(summary.unreadCount, 2)
        XCTAssertEqual(summary.unreadIDs, ["p-1", "p-3"])
        XCTAssertEqual(summary.latestUnreadDate, t0.addingTimeInterval(500))

        // Without readIDs, all 5 partner updates appear even though RecentFeed.build caps to 3 rows.
        let full = RecentFeed.unreadSummary(activities: activities)
        XCTAssertEqual(full.unreadCount, 5)
        XCTAssertEqual(full.unreadIDs, ["p-1", "p-2", "p-3", "p-4", "p-5"])
    }

    // MARK: - A-16: SyncMerger Conflict Revision Classification

    func testSyncMergerPreservesConflictRevisionsForCollectionMemoryAndPhotoNote() {
        let t0 = Date(timeIntervalSince1970: 1_764_500_000)
        let baseDay = SyncRecord(type: .collectionMemory, id: "cm-1", fields: [
            "scopeRaw": .string("day"),
            "scopeKey": .string("2026-06-15"),
            "text": .string("Original day note"),
            "authorAccountID": .string(SyncAccountMap.localAlias),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
        ])
        var localDay = baseDay
        localDay.set("text", "Mac edited day note")
        localDay.set("updatedAt", t0.addingTimeInterval(60))
        var serverDay = baseDay
        serverDay.set("text", "iPhone edited day note")
        serverDay.set("updatedAt", t0.addingTimeInterval(120))

        let mergedDay = SyncMerger.merge(base: baseDay, local: localDay, server: serverDay)
        XCTAssertEqual(mergedDay.merged.string("text"), "iPhone edited day note")
        XCTAssertEqual(mergedDay.keptRevisions.count, 1)
        let dayRev = mergedDay.keptRevisions[0]
        XCTAssertEqual(dayRev.string("memoryID"), "cm-1")
        XCTAssertEqual(dayRev.string("text"), "Mac edited day note")
        XCTAssertEqual(dayRev.string("reason"), "conflict:CollectionMemory:")
        XCTAssertTrue(SyncMerger.isConflictReason(dayRev.string("reason")))
        XCTAssertEqual(SyncMerger.targetType(ofRevisionReason: dayRev.string("reason")), .collectionMemory)

        // PhotoNote concurrent edit conflict
        let baseNote = SyncRecord(type: .photoNote, id: "pn-1", fields: [
            "mediaID": .reference("m-1"),
            "authorAccountID": .string(SyncAccountMap.localAlias),
            "text": .string("Initial draft"),
            "createdAt": .date(t0),
            "updatedAt": .date(t0),
        ])
        var localNote = baseNote
        localNote.set("text", "Mac photo note")
        localNote.set("updatedAt", t0.addingTimeInterval(180))
        var serverNote = baseNote
        serverNote.set("text", "iPhone photo note")
        serverNote.set("updatedAt", t0.addingTimeInterval(90))

        let mergedNote = SyncMerger.merge(base: baseNote, local: localNote, server: serverNote)
        XCTAssertEqual(mergedNote.merged.string("text"), "Mac photo note")
        XCTAssertEqual(mergedNote.keptRevisions.count, 1)
        let noteRev = mergedNote.keptRevisions[0]
        XCTAssertEqual(noteRev.string("memoryID"), "pn-1")
        XCTAssertEqual(noteRev.string("text"), "iPhone photo note")
        XCTAssertEqual(noteRev.string("reason"), "conflict:PhotoNote")
        XCTAssertTrue(SyncMerger.isConflictReason(noteRev.string("reason")))
        XCTAssertEqual(SyncMerger.targetType(ofRevisionReason: noteRev.string("reason")), .photoNote)

        // Restore reason classification
        XCTAssertFalse(SyncMerger.isConflictReason(SyncMerger.restoreReason(for: .collectionMemory)))
        XCTAssertEqual(
            SyncMerger.targetType(ofRevisionReason: SyncMerger.restoreReason(for: .photoNote)),
            .photoNote
        )
    }
}
