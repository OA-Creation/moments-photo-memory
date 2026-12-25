import Foundation
import XCTest
@testable import MomentsCore

@MainActor
final class PeopleSharingTests: XCTestCase {
    func testTheFakeInvitesAndSharesLikeTheRealOne() async throws {
        let sharing = FakePeopleSharing()
        sharing.problem = .offline
        do {
            _ = try await sharing.makeLink(tripIDs: ["kyoto"])
            XCTFail("offline")
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, .offline) }
        XCTAssertTrue(sharing.people.isEmpty)

        sharing.problem = nil
        let link = try await sharing.makeLink(tripIDs: ["kyoto"])
        let again = try await sharing.linkAgain(for: link.person)
        XCTAssertEqual(again, link)
        XCTAssertEqual(sharing.people.map(\.state), [.waiting])

        sharing.opened(link.person, accountID: "_guest")
        try sharing.setTrip("oslo", shared: true, with: link.person)
        XCTAssertEqual(sharing.people(sharing: "oslo").map(\.accountID), ["_guest"])
        do {
            _ = try await sharing.linkAgain(for: link.person)
            XCTFail("a used link is never handed out again")
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, .changed) }
    }

    func testWhoSeesAChapterLeavesOutWhoLeftAndWhoSharesWithMe() {
        let sharing = FakePeopleSharing.example()
        XCTAssertEqual(sharing.people(sharing: "example-trip-1").map(\.id), [.first, .guest("joined")])
        XCTAssertEqual(sharing.people(sharing: "example-trip-4").map(\.id), [])
    }
}
