import Foundation
import MomentsCore
import XCTest

final class WidgetSnapshotBuilderTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testEmptyLibraryProducesCleanEmptySnapshot() {
        let now = date(2026, 12, 17)
        let snapshot = WidgetSnapshotBuilder.build(photos: [], now: now, calendar: utcCalendar)

        XCTAssertEqual(snapshot.calendarDayKey, "2026-12-17")
        XCTAssertTrue(snapshot.onThisDay.isEmpty)
        XCTAssertNil(snapshot.latestFromPartner)
        XCTAssertTrue(snapshot.referencedThumbnailFilenames.isEmpty)

        let redacted = snapshot.lockScreenRedacted()
        XCTAssertEqual(redacted.calendarDayKey, "2026-12-17")
        XCTAssertNil(redacted.onThisDay)
        XCTAssertNil(redacted.latestFromPartner)
    }

    func testSealedBlindBoxPartnerMemoryHidesTextEverywhereUntilOwnMemorySaved() throws {
        let now = date(2026, 12, 17)
        let secret = "TOP_SECRET_BLIND_BOX_SURPRISE_LINE"
        let sealedPhoto = WidgetSnapshotBuilder.PhotoInput(
            photoID: "photo-sealed",
            tripID: "trip-kyoto",
            chapterName: "Kyoto Autumn",
            placeName: "Kiyomizu",
            coarseCity: "Kyoto",
            captureDate: date(2024, 12, 17),
            localDayKey: "2024-12-17",
            isFavorite: true,
            memories: [
                .init(id: "mem-sealed", text: secret, isOwn: false, createdAt: now.addingTimeInterval(-300), isSealedUntilBothWritten: true),
            ]
        )

        let snapshot = WidgetSnapshotBuilder.build(
            photos: [sealedPhoto],
            partnerDisplayName: "Lin",
            now: now,
            calendar: utcCalendar
        )

        // Partner Latest card indicates a new memory exists, but is masked with nil snippet.
        let latest = try XCTUnwrap(snapshot.latestFromPartner)
        XCTAssertTrue(latest.isBlindBoxMasked)
        XCTAssertNil(latest.memorySnippet)
        XCTAssertEqual(latest.deepLinkPath, "memory/mem-sealed")

        // On This Day still shows the favorited photo, but partnerMemory is completely omitted.
        XCTAssertEqual(snapshot.onThisDay.count, 1)
        XCTAssertNil(snapshot.onThisDay.first?.partnerMemory)

        // Encoded JSON for both full and lock-screen snapshots must contain zero sealed prose.
        let fullJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(snapshot), encoding: .utf8) ?? ""
        let lockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(snapshot.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(fullJSON.contains(secret))
        XCTAssertFalse(lockJSON.contains(secret))

        // Once the viewer saves their own memory on the same photo, blind-box opens together.
        let openedPhoto = WidgetSnapshotBuilder.PhotoInput(
            photoID: "photo-sealed",
            tripID: "trip-kyoto",
            chapterName: "Kyoto Autumn",
            coarseCity: "Kyoto",
            captureDate: date(2024, 12, 17),
            localDayKey: "2024-12-17",
            isFavorite: true,
            memories: [
                .init(id: "mem-sealed", text: secret, isOwn: false, createdAt: now.addingTimeInterval(-300), isSealedUntilBothWritten: true),
                .init(id: "mem-own", text: "My own memory saved.", isOwn: true, createdAt: now.addingTimeInterval(-60)),
            ]
        )
        let opened = WidgetSnapshotBuilder.build(photos: [openedPhoto], partnerDisplayName: "Lin", now: now, calendar: utcCalendar)
        XCTAssertEqual(opened.latestFromPartner?.isBlindBoxMasked, false)
        XCTAssertEqual(opened.latestFromPartner?.memorySnippet, secret)
        XCTAssertEqual(opened.onThisDay.first?.partnerMemory?.snippet, secret)
        // Lock-screen snapshot STILL hides all prose even after unsealing.
        let openedLockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(opened.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(openedLockJSON.contains(secret))
    }

    func testPartnerNameRulesFallbackTrimAndNeverLeakToLockScreen() throws {
        let now = date(2026, 12, 17)
        let photo = WidgetSnapshotBuilder.PhotoInput(
            photoID: "p-1",
            captureDate: now,
            memories: [.init(id: "m-1", text: "Hot cocoa by the canal.", isOwn: false, createdAt: now)]
        )

        // Custom CJK name
        let cjk = WidgetSnapshotBuilder.build(photos: [photo], partnerDisplayName: "  小满  ", now: now, calendar: utcCalendar)
        XCTAssertEqual(cjk.latestFromPartner?.partnerDisplayName, "小满")
        XCTAssertEqual(cjk.latestFromPartner?.authorInitial, "小")
        let lockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(cjk.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(lockJSON.contains("小满"))

        // Empty custom name falls back to localized defaultPartnerName
        let localizedFallback = WidgetSnapshotBuilder.build(
            photos: [photo], partnerDisplayName: "   \n ", defaultPartnerName: "另一半", now: now, calendar: utcCalendar
        )
        XCTAssertEqual(localizedFallback.latestFromPartner?.partnerDisplayName, "另一半")
        XCTAssertEqual(localizedFallback.latestFromPartner?.authorInitial, "另")

        // Empty custom and empty default fall back to "Partner"
        let ultimate = WidgetSnapshotBuilder.build(
            photos: [photo], partnerDisplayName: "", defaultPartnerName: "   ", now: now, calendar: utcCalendar
        )
        XCTAssertEqual(ultimate.latestFromPartner?.partnerDisplayName, "Partner")
        XCTAssertEqual(ultimate.latestFromPartner?.authorInitial, "P")
    }

    func testOnThisDayUsesPickerRulesAndLeapDayAndPartnerLatestSelectsNewest() {
        let now = date(2026, 2, 28) // non-leap year: includes Feb 29 fallback
        let photos: [WidgetSnapshotBuilder.PhotoInput] = [
            .init(
                photoID: "leap-2024",
                tripID: "trip-1",
                chapterName: "Winter Trip",
                coarseCity: "Sapporo",
                captureDate: date(2024, 2, 29),
                localDayKey: "2024-02-29",
                memories: [
                    .init(id: "m-old", text: "Snow everywhere.", isOwn: false, createdAt: date(2024, 3, 1)),
                    .init(id: "m-own", text: "Warm ramen after.", isOwn: true, createdAt: date(2024, 3, 2)),
                ]
            ),
            .init(
                photoID: "screenshot-2025",
                captureDate: date(2025, 2, 28),
                localDayKey: "2025-02-28",
                isFavorite: true,
                isScreenshot: true
            ),
            .init(
                photoID: "today-2026",
                chapterName: "Home",
                captureDate: now,
                localDayKey: "2026-02-28",
                memories: [
                    .init(id: "m-newest", text: "Fresh partner memory today.", isOwn: false, createdAt: now.addingTimeInterval(-120)),
                    .init(id: "m-mine-newer", text: "My own newer line.", isOwn: true, createdAt: now.addingTimeInterval(-10)),
                ]
            ),
        ]

        let snapshot = WidgetSnapshotBuilder.build(photos: photos, myDisplayName: "OA", partnerDisplayName: "Lin", now: now, calendar: utcCalendar)

        // Screenshot and current-year photo excluded from On This Day; leap-day 2024 selected.
        XCTAssertEqual(snapshot.onThisDay.map(\.photoID), ["leap-2024"])
        XCTAssertEqual(snapshot.onThisDay.first?.yearsAgo, 2)
        XCTAssertEqual(snapshot.onThisDay.first?.coarseCity, "Sapporo")
        XCTAssertEqual(snapshot.onThisDay.first?.deepLinkPath, "photo/leap-2024")
        XCTAssertEqual(snapshot.onThisDay.first?.ownMemory?.authorInitial, "O")
        XCTAssertEqual(snapshot.onThisDay.first?.partnerMemory?.authorInitial, "L")

        // Latest partner memory ignores own newer memory and selects m-newest.
        XCTAssertEqual(snapshot.latestFromPartner?.memoryID, "m-newest")
        XCTAssertEqual(snapshot.latestFromPartner?.photoID, "today-2026")
        XCTAssertEqual(snapshot.latestFromPartner?.deepLinkPath, "memory/m-newest")
    }

    func testDebouncerCoalescesBurstsAndEnforcesMinimumInterval() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            private(set) var runCount = 0
            private(set) var sleepDurations: [TimeInterval] = []
            init(_ start: Date) { self.value = start }
            func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
            func advance(by seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
            func recordRun() { lock.lock(); runCount += 1; lock.unlock() }
            func recordSleep(_ seconds: TimeInterval) {
                lock.lock()
                sleepDurations.append(seconds)
                value = value.addingTimeInterval(seconds)
                lock.unlock()
            }
        }

        let clock = Clock(Date(timeIntervalSince1970: 1_765_880_000))
        let debouncer = WidgetRefreshDebouncer(
            minimumInterval: 30,
            now: { clock.now() },
            sleep: { seconds in
                clock.recordSleep(seconds)
                await Task.yield()
            },
            action: { clock.recordRun() }
        )

        // Burst: leading request runs immediately; 4 rapid requests within 30s coalesce into 1 trailing run.
        await debouncer.request()
        clock.advance(by: 2)
        await debouncer.request()
        clock.advance(by: 3)
        await debouncer.request()
        clock.advance(by: 4)
        await debouncer.request()
        await debouncer.request()
        await debouncer.waitUntilIdle()

        XCTAssertEqual(clock.runCount, 2, "Expected 1 leading run + 1 coalesced trailing run")
        XCTAssertEqual(clock.sleepDurations.count, 1)
        XCTAssertGreaterThan(clock.sleepDurations[0], 0)
        XCTAssertLessThanOrEqual(clock.sleepDurations[0], 30)

        // After >= 30s elapsed, a new request executes immediately without sleeping.
        clock.advance(by: 35)
        await debouncer.request()
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 3)
        XCTAssertEqual(clock.sleepDurations.count, 1)
    }

    func testWidgetDeepLinkParsingCoversValidSlashIDsCaseInsensitivityAndInvalidURLs() throws {
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/photo/p-123"))), .photo("p-123"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/memory/m-456"))), .memory("m-456"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/chapter/c-789"))), .chapter("c-789"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "MOMENTS://OPEN/photo/ABC/L0/001"))), .photo("ABC/L0/001"))

        // Legitimate ID formats used across Moments (UUIDs, colon-scoped IDs, custom chapterPageIDs, Photos local identifiers).
        let legitimateLinks: [PageLink] = [
            .photo("550E8400-E29B-41D4-A716-446655440000"),
            .memory("550E8400-E29B-41D4-A716-446655440000"),
            .chapter("couple:together-start"),
            .memory("daily:550E8400-E29B-41D4-A716-446655440000:couple"),
            .chapter("chapter.550E8400-E29B-41D4-A716-446655440000"),
            .photo("4F2C9A1E-1234-5678-9ABC-DEF012345678/L0/001"),
            .daily(nil),
            .daily("dm-550E8400-E29B-41D4-A716-446655440000"),
        ]
        for link in legitimateLinks {
            let url = try XCTUnwrap(WidgetDeepLink.url(for: link), "Must build deep link URL for \(link)")
            XCTAssertEqual(WidgetDeepLink.pageLink(from: url), link, "Must round-trip legitimate deep link: \(url)")
        }

        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "https://open/photo/p-1"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://other/photo/p-1"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/photo/"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/unknown/1"))))

        // Reject whitespace, control characters, dot-traversal, empty segments, query, fragment, userinfo, and port.
        let malformedURLs = [
            "moments://open/photo/%20%20",
            "moments://open/chapter/%20",
            "moments://open/photo/p%201",
            "moments://open/memory/m%091",
            "moments://open/photo/p%0A1",
            "moments://open/memory/m%001",
            "moments://open/chapter/c%1F1",
            "moments://open/photo/%2e%2e",
            "moments://open/photo/a/../b",
            "moments://open/photo/.",
            "moments://open/photo/p-1/",
            "moments://open/photo//p-1",
            "moments://open/photo/p-1?foo=bar",
            "moments://open/photo/p-1?",
            "moments://open/photo/p-1#frag",
            "moments://open/photo/p-1#",
            "moments://user@open/photo/p-1",
            "moments://user:pass@open/photo/p-1",
            "moments://@open/photo/p-1",
            "moments://open:8080/photo/p-1",
            "moments://open/photo/" + String(repeating: "a", count: 257),
        ]
        for raw in malformedURLs {
            let url = try XCTUnwrap(URL(string: raw), "Fixture must parse as URL: \(raw)")
            XCTAssertNil(WidgetDeepLink.pageLink(from: url), "Expected malformed deep link to be rejected: \(raw)")
        }
    }
}
