import XCTest
@testable import MomentsCore

final class InvitationLinkPlanTests: XCTestCase {
    private typealias Participant = InvitationLinkPlan.Participant

    private let owner = Participant(id: "owner", isOwner: true, hasAccepted: true, isWaiting: false, hasOneTimeLink: false)
    private let joined = Participant(id: "partner", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: true)
    /// Invited by an earlier version, by email in the system panel.
    private let byAddress = Participant(id: "by-email", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: false)
    private let byLink = Participant(id: "guest", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true)

    private func check(
        _ participants: [Participant], link: InvitationLinkPlan.Link, ended: [String], line: UInt = #line
    ) {
        let plan = InvitationLinkPlan(for: participants)
        XCTAssertEqual(plan.link, link, line: line)
        XCTAssertEqual(plan.ended, ended, line: line)
    }

    func testANewShareGetsAOneTimeLink() {
        check([owner], link: .new, ended: [])
        check([], link: .new, ended: [])
    }

    func testSendingAgainKeepsTheLinkAlreadySent() {
        check([owner, byLink], link: .sentBefore(participantID: "guest"), ended: [])
    }

    func testOnlyOneInvitationStaysOpen() {
        // Were both open, one could let a third person in after the other.
        check([owner, byAddress], link: .new, ended: ["by-email"])
        check([owner, byAddress, byLink], link: .sentBefore(participantID: "guest"), ended: ["by-email"])
        var second = byLink
        second.id = "guest-2"
        check([owner, byLink, second], link: .sentBefore(participantID: "guest"), ended: ["guest-2"])
    }

    func testOnceSomeoneJoinedEveryOpenInvitationEnds() {
        check([owner, joined], link: .share, ended: [])
        check([owner, byLink, joined, byAddress], link: .share, ended: ["guest", "by-email"])
    }

    func testSomeoneWhoLeftCannotComeBackByTheOldLink() {
        let left = Participant(id: "left", isOwner: false, hasAccepted: false, isWaiting: false, hasOneTimeLink: true)
        check([owner, left], link: .new, ended: ["left"])
        check([owner, left, byLink], link: .sentBefore(participantID: "guest"), ended: ["left"])
        check([owner, left, joined], link: .share, ended: ["left"])
    }
}
