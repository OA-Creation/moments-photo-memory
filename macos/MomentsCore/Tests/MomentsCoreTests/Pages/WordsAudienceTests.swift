import Foundation
import XCTest
@testable import MomentsCore

/// "Only me" may be said only when nobody else will read the words. All data
/// is synthetic.
final class WordsAudienceTests: XCTestCase {
    private func audience(
        account: SyncStatusFacts.Account = .signedIn,
        _ sharing: SyncStatusFacts.Sharing,
        settled: Bool = true,
        shared: Set<String>? = ["open"],
        zone: Set<String> = [],
        chapter: String?,
        othersCopy: Bool = false,
        unplaced: Bool = false,
        chapterMissing: Bool = false
    ) -> WordsAudience {
        WordsAudience.resolve(
            account: account, sharing: sharing, isShareStateSettled: settled, sharedChapterIDs: shared,
            zoneChapterIDs: zone, chapterID: chapter, isOnOtherPersonsPhoto: othersCopy, isPhotoUnplaced: unplaced,
            isChapterMissing: chapterMissing
        )
    }

    func testTheChapterDecides() {
        XCTAssertEqual(audience(.joined, chapter: "open"), .bothOfUs)
        XCTAssertEqual(audience(.joined, shared: nil, chapter: "open"), .bothOfUs)
        XCTAssertEqual(audience(.joined, chapter: "secret"), .onlyMe)
        XCTAssertEqual(audience(.joined, chapter: nil), .onlyMe)
        XCTAssertEqual(audience(.joined, chapter: "secret", othersCopy: true), .bothOfUs)
    }

    func testAnInvitationNotYetAcceptedIsNotPrivate() {
        XCTAssertEqual(audience(.invited, chapter: "open"), .unsure)
        XCTAssertEqual(audience(.invited, chapter: "secret"), .onlyMe)
    }

    func testNothingSharedIsPrivateOnlyOnceICloudHasAnswered() {
        XCTAssertEqual(audience(.none, shared: [], chapter: "open"), .onlyMe)
        XCTAssertEqual(audience(.none, settled: false, shared: [], chapter: "open"), .unsure)
        XCTAssertEqual(audience(account: .checking, .none, chapter: "open"), .unsure)
        XCTAssertEqual(audience(account: .signedOut, .none, chapter: "open"), .unsure)
        XCTAssertEqual(audience(account: .unavailableInThisBuild, .none, settled: false, chapter: "open"), .onlyMe)
    }

    func testAShareWhoseChaptersHaveNotArrivedPromisesNothing() {
        XCTAssertEqual(audience(.joining, chapter: "secret"), .unsure)
        XCTAssertEqual(audience(.joined, shared: [], chapter: "secret"), .unsure)
    }

    /// The zone can hold a chapter before the list of chosen chapters says
    /// so, and still holds it for a while after it was taken out.
    func testAChapterOnlyTheZoneKnowsIsNotPrivate() {
        XCTAssertEqual(audience(.joined, zone: ["open", "new"], chapter: "new"), .unsure)
        XCTAssertEqual(audience(.joined, zone: ["open", "new"], chapter: "secret"), .onlyMe)
    }

    func testAPhotoInAChapterThisDeviceDoesNotHavePromisesNothing() {
        XCTAssertEqual(audience(.none, chapter: "elsewhere", chapterMissing: true), .unsure)
    }

    /// Its words follow the photo into a chapter later.
    func testAPhotoNotFoundInTheLibraryPromisesNothingWhileSharing() {
        XCTAssertEqual(audience(.joined, chapter: nil, unplaced: true), .unsure)
        XCTAssertEqual(audience(.invited, chapter: nil, unplaced: true), .unsure)
        XCTAssertEqual(audience(.none, chapter: nil, unplaced: true), .onlyMe)
    }
}
