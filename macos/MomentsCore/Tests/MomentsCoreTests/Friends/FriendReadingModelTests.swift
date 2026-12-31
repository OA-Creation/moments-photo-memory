import Observation
import XCTest
@testable import MomentsCore

/// What was read whole stays; what wasn't is never called gone or empty; and
/// nothing arrives once the page is closed.
@MainActor
final class FriendReadingModelTests: XCTestCase {
    private let zone = FriendChapterZone(
        zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_bea", database: .sharedDatabase
    )!
    private var answer: Result<FriendChapterReading, any Error> = .failure(FriendReadFailure.stuck)
    private var names: [String: String] = ["_bea": "Bea"]
    private var file: URL? = URL(fileURLWithPath: "/picture")
    private var kept: [Set<FriendPhotoID>] = []
    private var closed = 0
    private var meanwhile: () async -> Void = {}
    private var clock = Date(timeIntervalSince1970: 1_796_000_000)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private var card: FriendShelfCard {
        FriendShelfCard(zone: zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false)
    }

    private func model(earlier: FriendSeenChapter? = nil) -> FriendReadingModel {
        FriendReadingModel(card: card, tools: FriendReadingTools(
            read: { await self.meanwhile(); return try self.answer.get() },
            names: { self.names },
            picture: { _ in await self.meanwhile(); return self.file },
            keepOnly: { self.kept.append($0) },
            close: { self.closed += 1 }
        ), earlier: earlier, calendar: utc, now: { self.clock })
    }

    /// They may come after the chapter.
    private func namesCome(to model: FriendReadingModel) async throws {
        try await wait(until: "the names are there") { model.page?.starter != .unknown }
    }

    private func chapter(_ title: String? = "Kyoto", photos: Int = 1, isRead: Bool = true) -> FriendChapterReading {
        let times: [FriendPhotoTime] = Array(repeating: .taken("20261129T101200"), count: photos)
        var records: [FriendStoredRecord] = FriendPhotoID.newGroup(times, period: String(repeating: "a", count: 32)).map {
            FriendStoredRecord(type: "PreviewAsset", name: $0.name, creator: "_bea", modifier: "_bea", created: clock, fields: [:], isRead: isRead)
        }
        if let title {
            records.append(FriendStoredRecord(
                type: "Trip", name: "chapter1", creator: "_bea", modifier: "_bea", created: clock, fields: ["name": .string(title)]
            ))
        }
        return FriendChapterReading(records: records, zoneName: zone.zoneName, me: "_anna", starter: "_bea")
    }

    func testBeforeTheFirstReadOnlyTheCardIsKnown() async throws {
        let model = model()
        XCTAssertEqual(model.title, "Card")
        XCTAssertNil(model.page)
        XCTAssertNil(model.note)
        answer = .success(chapter())
        await model.refresh()
        XCTAssertEqual(model.title, "Kyoto")
        try await namesCome(to: model)
        XCTAssertEqual(model.page?.starter, .named("Bea"))
        XCTAssertNil(model.note)
        XCTAssertFalse(model.isReading)
        XCTAssertEqual(kept.map(\.count), [1])
    }

    func testOfflineTodaySaysWhenAndLaterSaysNoTime() async {
        let model = model()
        answer = .failure(FriendReadFailure.wait(seconds: 3))
        await model.refresh()
        XCTAssertEqual(model.note, .offline, "Never read: no time to say")
        XCTAssertNil(model.page)
        answer = .success(chapter())
        await model.refresh()
        let seenAt = clock
        clock += 60
        answer = .failure(FriendReadFailure.wait(seconds: 3))
        await model.refresh()
        XCTAssertEqual(model.note, .offlineSince(seenAt))
        XCTAssertEqual(model.page?.photoCount, 1)
        clock += 86_400
        await model.refresh()
        XCTAssertEqual(model.note, .offline)
        XCTAssertEqual(model.page?.photoCount, 1)
        XCTAssertEqual(kept.count, 1, "Nothing goes without a whole read")
    }

    func testWhatWasSeenComesBackWithThePage() async throws {
        let first = model()
        answer = .success(chapter())
        await first.refresh()
        try await namesCome(to: first)
        first.close()
        let again = model(earlier: try XCTUnwrap(first.seen))
        XCTAssertEqual(again.title, "Kyoto")
        names = [:]
        answer = .success(chapter(nil))
        await again.refresh()
        XCTAssertEqual(again.title, "Card")
        XCTAssertEqual(again.page?.starter, .named("Bea"), "A name that isn't told this time stays")
    }

    func testAStoppedChapterShowsNothingMore() async {
        let model = model()
        answer = .success(chapter())
        await model.refresh()
        answer = .failure(FriendReadFailure.notThere)
        await model.refresh()
        XCTAssertTrue(model.isGone)
        XCTAssertNil(model.page)
        XCTAssertNil(model.seen)
        XCTAssertEqual(kept.last, [])
    }

    func testEverythingElseIsOnlyNotLoaded() async {
        for failure in [FriendReadFailure.stuck, .nothingThere, .tokenExpired, .wrongAccount, .other("x 1")] {
            let model = model()
            answer = .success(chapter())
            await model.refresh()
            answer = .failure(failure)
            await model.refresh()
            XCTAssertEqual(model.note, .missing, "\(failure)")
            XCTAssertFalse(model.isGone)
            XCTAssertEqual(model.page?.photoCount, 1)
        }
        let model = model()
        answer = .success(chapter(isRead: false))
        await model.refresh()
        XCTAssertEqual(model.note, .missing)
    }

    func testNothingArrivesOnceClosed() async {
        let model = model()
        answer = .success(chapter())
        meanwhile = { model.close() }
        await model.refresh()
        XCTAssertNil(model.page)
        XCTAssertFalse(model.isReading)
        XCTAssertEqual(kept, [])
        XCTAssertEqual(closed, 1)
        await model.refresh()
        XCTAssertNil(model.page)
        let photo = chapter().photos[0].id
        let file = await model.picture(of: photo)
        XCTAssertNil(file)
        XCTAssertFalse(model.isFailed(photo))
    }

    func testForAnotherAccountNothingStaysEvenOnAClosedPage() async {
        let model = model()
        answer = .success(chapter())
        await model.refresh()
        model.close()
        XCTAssertNotNil(model.page, "It is still there while the page goes away")
        XCTAssertFalse(model.isForgotten)
        model.close(forgetting: true)
        XCTAssertNil(model.seen)
        XCTAssertTrue(model.isForgotten)
        XCTAssertEqual(closed, 1)
    }

    /// The request for the names may hang long after the chapter is here.
    func testNamesThatDoNotComeHoldNothingUp() async throws {
        var isStuck = true
        let limit = ContinuousClock.now + .seconds(10)
        let read = chapter()
        let tools = FriendReadingTools(
            read: { read },
            names: {
                while isStuck, !Task.isCancelled, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(5)) }
                return ["_bea": "Bea"]
            },
            picture: { _ in nil }, keepOnly: { _ in }, close: {}
        )
        let model = FriendReadingModel(card: card, tools: tools)
        await model.refresh()
        XCTAssertEqual(model.page?.starter, .unknown, "The chapter waits for the names")
        XCTAssertFalse(model.isReading)
        isStuck = false
        try await namesCome(to: model)
        XCTAssertEqual(model.page?.starter, .named("Bea"))
        // Closed while they are still missing: what was read stays, no name arrives.
        isStuck = true
        let closing = FriendReadingModel(card: card, tools: tools)
        await closing.refresh()
        closing.close()
        isStuck = false
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(closing.seen?.page.starter, .unknown)
    }

    func testAPictureThatCannotBeDecodedIsAFailedOne() async {
        let model = model()
        let chapter = chapter()
        answer = .success(chapter)
        await model.refresh()
        file = URL(fileURLWithPath: "/picture")
        _ = await model.picture(of: chapter.photos[0].id)
        model.cannotDecode(chapter.photos[0].id)
        XCTAssertTrue(model.isFailed(chapter.photos[0].id))
        XCTAssertEqual(model.note, .missing)
    }

    func testTheNewestReadWins() async {
        let model = model()
        var reads = 0
        meanwhile = {
            reads += 1
            guard reads == 1 else { return }
            self.answer = .success(self.chapter("Newer"))
            await model.refresh()
            self.answer = .failure(FriendReadFailure.outdated)
        }
        await model.refresh()
        XCTAssertEqual(model.title, "Newer")
        XCTAssertNil(model.note)
        XCTAssertFalse(model.isReading)
    }

    func testLeavingDuringAReadSaysNothing() async {
        let model = model()
        answer = .failure(CancellationError())
        await model.refresh()
        XCTAssertNil(model.note)
        XCTAssertFalse(model.isReading)
    }

    func testAPictureThatFailedIsTriedAgainAfterARead() async {
        let model = model()
        let chapter = chapter()
        let photo = chapter.photos[0].id
        answer = .success(chapter)
        await model.refresh()
        file = nil
        _ = await model.picture(of: photo)
        XCTAssertTrue(model.isFailed(photo))
        XCTAssertEqual(model.note, .missing)
        let before = model.attempt
        await model.refresh()
        XCTAssertGreaterThan(model.attempt, before)
        file = URL(fileURLWithPath: "/picture")
        _ = await model.picture(of: photo)
        XCTAssertFalse(model.isFailed(photo))
        XCTAssertNil(model.note)
        // One that was taken out fails no more.
        file = nil
        _ = await model.picture(of: photo)
        answer = .success(self.chapter())
        await model.refresh()
        XCTAssertNil(model.note)
    }
}
