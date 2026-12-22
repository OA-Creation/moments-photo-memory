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
        chapter: String?,
        othersCopy: Bool = false,
        onlyHere: Bool = false
    ) -> WordsAudience {
        WordsAudience.resolve(
            account: account, sharing: sharing, isShareStateSettled: settled, sharedChapterIDs: shared,
            chapterID: chapter, isOnOtherPersonsCopy: othersCopy, isOnlyOnThisPhone: onlyHere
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

    func testAPhotoOutsideTheLibraryKeepsItsWordsHere() {
        XCTAssertEqual(audience(.joined, chapter: nil, onlyHere: true), .onlyMe)
    }
}
