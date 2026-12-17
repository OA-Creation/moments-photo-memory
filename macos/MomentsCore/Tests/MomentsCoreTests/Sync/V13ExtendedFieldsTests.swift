import Foundation
import XCTest
@testable import MomentsCore

/// Tests for V13-2 MomentsCore primitives:
/// - `CoupleRitualsFlag` default-off gate & override behavior
/// - `CalendarDay` strict `YYYY-MM-DD` ISO encoding/parsing
/// - `PromotedDailySource` coding, earliest-first reply normalization, privacy scrubbing & byte budget
/// - `SyncArrival` / `SyncArrivalNotices` blind-box anti-spoiler guarantees
final class V13ExtendedFieldsTests: XCTestCase {

    // MARK: - CoupleRitualsFlag

    func testCoupleRitualsFlagDefaultsOffAndSupportsOverrides() {
        let suiteName = "com.moments.tests.couple-rituals-flag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(CoupleRitualsFlag.defaultsKey, "MomentsCoupleRituals")
        XCTAssertFalse(CoupleRitualsFlag.defaultEnabled)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))
    }

    // MARK: - CalendarDay ISO YYYY-MM-DD

    func testCalendarDayISORoundTripsValidDatesIncludingLeapDays() throws {
        let samples: [(CalendarDay, String)] = [
            (CalendarDay(year: 2026, month: 1, day: 5), "2026-01-05"),
            (CalendarDay(year: 2024, month: 2, day: 29), "2024-02-29"),
            (CalendarDay(year: 2000, month: 2, day: 29), "2000-02-29"),
            (CalendarDay(year: 99, month: 3, day: 9), "0099-03-09"),
            (CalendarDay(year: 2026, month: 12, day: 31), "2026-12-31"),
        ]
        for (day, iso) in samples {
            XCTAssertEqual(day.isoString, iso)
            XCTAssertEqual(CalendarDay(isoString: iso), day)
        }
    }

    func testCalendarDayISORejectsMalformedAndImpossibleDates() {
        let invalid = [
            "",
            "2026-1-5",
            "2026-01-5",
            "2026/01/05",
            " 2026-01-05",
            "2026-01-05 ",
            "2026-01-05T00:00:00Z",
            "2025-02-29",
            "1900-02-29",
            "2026-04-31",
            "2026-00-10",
            "2026-13-01",
            "2026-01-00",
            "0000-01-01",
            "abcd-ef-gh",
            "٢٠٢٦-١٢-١٧",
        ]
        for raw in invalid {
            XCTAssertNil(CalendarDay(isoString: raw), "Expected nil for \(raw)")
        }
    }

    // MARK: - PromotedDailySource

    func testPromotedDailySourceNormalizesRepliesScrubsAccountIDsAndRoundTrips() throws {
        let published = Date(timeIntervalSince1970: 1_765_800_000)
        let source = PromotedDailySource(
            authorDisplayName: "  A-Jie  ",
            circleName: "  Coffee Friends  ",
            circleKindRaw: "group",
            publishedAtMs: PromotedDailySource.timestampMs(published),
            remarkText: "  Warm sunlight by the window  ",
            friendReplies: [
                PromotedDailyReplySnapshot(id: "r-late", authorDisplayName: "Lin", text: "Second reply", createdAtMs: 2_000),
                PromotedDailyReplySnapshot(id: "r-early", authorDisplayName: "_0123456789abcdef0123", text: "First reply", createdAtMs: 1_000),
                PromotedDailyReplySnapshot(id: "r-early", authorDisplayName: "Duplicate", text: "Duplicate ignored", createdAtMs: 1_000),
                PromotedDailyReplySnapshot(id: "r-blank", authorDisplayName: "Blank", text: "   \n ", createdAtMs: 1_500),
                PromotedDailyReplySnapshot(id: "r-local-name", authorDisplayName: SyncAccountMap.localAlias, text: "Masked local alias", createdAtMs: 1_750),
                PromotedDailyReplySnapshot(id: "r-explicit-acct", authorDisplayName: "_friend-secret", text: "Explicit forbidden account", createdAtMs: 1_800),
            ],
            sourceDailyMomentID: "dm-42",
            forbiddenAccountIDs: ["_friend-secret"]
        )

        let json = try XCTUnwrap(source.encodedJSON())
        XCTAssertFalse(json.contains("_0123456789abcdef0123"))
        XCTAssertFalse(json.contains("_friend-secret"))
        XCTAssertFalse(json.contains(SyncAccountMap.localAlias))

        let decoded = try XCTUnwrap(PromotedDailySource.decode(from: json))
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.authorDisplayName, "A-Jie")
        XCTAssertEqual(decoded.circleName, "Coffee Friends")
        XCTAssertEqual(decoded.circleKind, .group)
        XCTAssertEqual(decoded.publishedAtMs, PromotedDailySource.timestampMs(published))
        XCTAssertEqual(decoded.remarkText, "Warm sunlight by the window")
        XCTAssertEqual(decoded.sourceDailyMomentID, "dm-42")
        XCTAssertEqual(decoded.friendReplies.map(\.id), ["r-early", "r-local-name", "r-explicit-acct", "r-late"])
        XCTAssertEqual(decoded.friendReplies.map(\.authorDisplayName), ["", "", "", "Lin"])

        XCTAssertNil(PromotedDailySource.decode(from: nil))
        XCTAssertNil(PromotedDailySource.decode(from: "   "))
        XCTAssertNil(PromotedDailySource.decode(from: "{not-json"))
    }

    func testPromotedDailySourceTrimsTrailingRepliesToHonorByteBudget() throws {
        let replies = (1...20).map { index in
            PromotedDailyReplySnapshot(
                id: String(format: "r-%02d", index),
                authorDisplayName: "Friend",
                text: String(repeating: "a", count: 80),
                createdAtMs: Int64(index * 1_000)
            )
        }
        let source = PromotedDailySource(
            authorDisplayName: "A-Jie",
            circleName: "Friends",
            circleKindRaw: "direct",
            publishedAtMs: 1_765_800_000_000,
            remarkText: "Short note",
            friendReplies: replies,
            sourceDailyMomentID: "dm-budget"
        )

        let encoded = try XCTUnwrap(source.encodedJSON(maxBytes: 600))
        XCTAssertLessThanOrEqual(encoded.utf8.count, 600)
        let decoded = try XCTUnwrap(PromotedDailySource.decode(from: encoded))
        XCTAssertFalse(decoded.friendReplies.isEmpty)
        XCTAssertLessThan(decoded.friendReplies.count, 20)
        XCTAssertEqual(decoded.friendReplies.first?.id, "r-01", "earliest replies must be preserved first")
    }

    // MARK: - Blind-Box Anti-Spoiler in SyncArrivals

    func testSealedSyncArrivalAlwaysEmptiesTextAtSource() throws {
        let direct = SyncArrival(kind: .memory, recordID: "m-sealed", memoryID: "m-sealed", text: "Top secret surprise", isSealed: true)
        XCTAssertTrue(direct.isSealed)
        XCTAssertEqual(direct.text, "")

        let server = InMemorySyncServer()
        let owner = try SimulatedDevice(
            account: SyncFixtures.ownerAccount,
            partner: SyncFixtures.partnerAccount,
            server: server,
            database: .privateDatabase,
            records: [
                SyncFixtures.trip("t1", name: "Trip"),
                SyncFixtures.media("m1", trip: "t1"),
            ]
        )
        let partner = try SimulatedDevice(
            account: SyncFixtures.partnerAccount,
            partner: SyncFixtures.ownerAccount,
            server: server,
            database: .sharedDatabase
        )
        owner.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(owner.local.records.values)))
        owner.driver.send()
        partner.driver.fetch()
        partner.coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: Array(partner.local.records.values)))

        var sealedMemory = SyncFixtures.memory("mem-blind", media: "m1", text: "Surprise anniversary letter", at: 100)
        sealedMemory["sealedUntilBothWritten"] = .bool(true)
        partner.edit(sealedMemory)
        partner.driver.send()

        owner.driver.fetch()
        XCTAssertEqual(owner.driver.lastArrivals, [
            SyncArrival(kind: .memory, recordID: "mem-blind", memoryID: "mem-blind", text: "", isSealed: true)
        ])
        let stored = try XCTUnwrap(owner.local.record(for: SyncRecordKey(.memory, "mem-blind")))
        XCTAssertEqual(stored.string("text"), "Surprise anniversary letter")
        XCTAssertEqual(stored.bool("sealedUntilBothWritten"), true)

        // Empty sealed memory still produces no arrival.
        var emptySealed = SyncFixtures.memory("mem-empty-blind", media: "m1", text: "   ", at: 105)
        emptySealed["sealedUntilBothWritten"] = .bool(true)
        partner.edit(emptySealed)
        partner.driver.send()
        owner.driver.fetch()
        XCTAssertTrue(owner.driver.lastArrivals.isEmpty)
    }
}
