import MomentsCore
import XCTest
@testable import MomentsPhone

/// The lists of chapters say that one is shared, and never that only you see
/// one: another device can have shared it a moment ago. All data is synthetic.
@MainActor
final class ChapterSharingLabelTests: XCTestCase {
    private var wasEnabled = false

    /// On in the app, off in the unit-test host. The shelf is built from it.
    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws { PhotoReplica.isEnabled = wasEnabled }

    private func option(shared: Bool, day: Date?) -> DailyPromotionChapterOption {
        DailyPromotionChapterOption(
            id: "chapter", name: "Winter Coast", startDate: day, endDate: day,
            isSharedWithPartner: shared, matchesCaptureDate: false, coverPhotoID: nil
        )
    }

    func testKeepingADailyPhotoPromisesNothingAboutAChapterNotKnownToBeShared() throws {
        let day = Date(timeIntervalSince1970: 949_590_000)
        let dates = try XCTUnwrap(DailyPromoteSheet.subtitle(for: option(shared: false, day: day)))
        XCTAssertFalse(dates.isEmpty)
        XCTAssertFalse(dates.contains("·"), dates)
        XCTAssertFalse(dates.contains("Only you"), dates)
        XCTAssertNil(DailyPromoteSheet.subtitle(for: option(shared: false, day: nil)))

        XCTAssertEqual(DailyPromoteSheet.subtitle(for: option(shared: true, day: day)), "\(dates) · Shared chapter")
        XCTAssertEqual(DailyPromoteSheet.subtitle(for: option(shared: true, day: nil)), "Shared chapter")
    }

    func testChoosingChaptersToShareMarksOnlyTheSharedOnes() {
        XCTAssertNil(PhoneShareChaptersPickerView.pill(isShared: false))
        XCTAssertEqual(PhoneShareChaptersPickerView.pill(isShared: true)?.text, "Shared")
        XCTAssertEqual(PhoneShareChaptersPickerView.pill(isShared: true)?.positive, true)
    }

    /// A chapter only a guest has, or whose link still waits, has the mark too.
    /// With nobody but today's partner in the list every card stays as it was.
    func testACardIsMarkedForEverybodyWhoHasTheChapter() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        // The app's root view does this; nothing builds the shelf without it.
        for _ in 0..<200 where session.shelf.cards.count < 3 {
            await session.shelf.refresh()
            try await Task.sleep(for: .milliseconds(25))
        }
        let chapterIDs: [String] = try XCTUnwrap(session.demo?.chapterIDs)
        XCTAssertEqual(Set(session.shelf.cards.map(\.id)), Set(chapterIDs))
        PhoneSession.configureSharingDemo(mode: "ownerSharing", session: session, chapterIDs: chapterIDs)
        for id in chapterIDs.dropFirst() { session.status.setTrip(id, shared: false) }
        func marked() -> Set<String> {
            session.syncSharedChapterIDs()
            let cards: [ChapterCard] = session.shelf.cards.filter { (card: ChapterCard) -> Bool in card.showsSharedMark }
            return Set(cards.map(\.id))
        }
        let first = SharedPerson(id: .first, state: .joined, tripIDs: [chapterIDs[0]])
        let before: [ChapterCard] = session.shelf.cards
        XCTAssertEqual(marked(), [chapterIDs[0]])
        session.status.demoPeopleSharing = FakePeopleSharing(people: [first])
        XCTAssertEqual(marked(), [chapterIDs[0]])
        XCTAssertEqual(session.shelf.cards, before)

        let waiting = SharedPerson(id: .guest("a"), state: .waiting, tripIDs: [chapterIDs[1]])
        let gone = SharedPerson(id: .guest("b"), state: .left, tripIDs: [chapterIDs[2]])
        session.status.demoPeopleSharing = FakePeopleSharing(people: [first, waiting, gone])
        XCTAssertEqual(marked(), [chapterIDs[0], chapterIDs[1]])
        let card: ChapterCard = try XCTUnwrap(session.shelf.cards.first { (card: ChapterCard) -> Bool in card.id == chapterIDs[1] })
        XCTAssertFalse(card.isShared, "today's partner does not have it")
    }
}
