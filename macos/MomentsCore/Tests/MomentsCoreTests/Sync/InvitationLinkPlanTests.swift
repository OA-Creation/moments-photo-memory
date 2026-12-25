import XCTest
@testable import MomentsCore

final class InvitationLinkPlanTests: XCTestCase {
    private typealias Participant = InvitationLinkPlan.Participant

    private let owner = Participant(id: "owner", isOwner: true, hasAccepted: true, waitsWithOneTimeLink: false)

    func testANewShareGetsAOneTimeLink() {
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner]), .makeOneTimeLink)
        XCTAssertEqual(InvitationLinkPlan.plan(for: []), .makeOneTimeLink)
    }

    func testSendingAgainKeepsTheLinkAlreadySent() {
        let waiting = Participant(id: "guest", isOwner: false, hasAccepted: false, waitsWithOneTimeLink: true)
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner, waiting]), .sendAgain(participantID: "guest"))
    }

    func testSomeoneAddedByAddressWhoNeverJoinedDoesNotStopANewLink() {
        // Invited by an earlier version, through the system panel.
        let added = Participant(id: "by-email", isOwner: false, hasAccepted: false, waitsWithOneTimeLink: false)
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner, added]), .makeOneTimeLink)
        let waiting = Participant(id: "guest", isOwner: false, hasAccepted: false, waitsWithOneTimeLink: true)
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner, added, waiting]), .sendAgain(participantID: "guest"))
    }

    func testOnceSomeoneJoinedNoLinkLetsAnotherPersonIn() {
        let joined = Participant(id: "partner", isOwner: false, hasAccepted: true, waitsWithOneTimeLink: false)
        let waiting = Participant(id: "guest", isOwner: false, hasAccepted: false, waitsWithOneTimeLink: true)
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner, joined]), .shareLink)
        XCTAssertEqual(InvitationLinkPlan.plan(for: [owner, waiting, joined]), .shareLink)
    }
}
