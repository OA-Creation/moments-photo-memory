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

    /// As iCloud reported it in the sharing lab on 2026-12-25: whoever left
    /// reads as waiting again, with the same link.
    func testSomeoneWhoLeftCannotComeBackByTheOldLink() {
        for isWaiting in [true, false] {
            let left = Participant(
                id: "left", isOwner: false, hasAccepted: false, isWaiting: isWaiting, hasOneTimeLink: true, wasTaken: true
            )
            check([owner, left], link: .new, ended: ["left"])
            check([owner, left, byLink], link: .sentBefore(participantID: "guest"), ended: ["left"])
            check([owner, left, joined], link: .share, ended: ["left"])
        }
    }

    func testWhoLeftIsToldFromWhoHasNotJoinedYet() {
        func read(_ participants: [Participant], before: [String]) -> InvitationLinkPlan.Joined {
            InvitationLinkPlan.Joined(before: before, participants: participants)
        }
        var left = joined
        left.hasAccepted = false
        left.isWaiting = true
        // Opened or not, a link nobody joined with stays.
        var opening = byLink
        opening.wasTaken = true
        XCTAssertEqual(read([owner, byLink], before: []).left, [])
        XCTAssertEqual(read([owner, opening], before: []).left, [])

        XCTAssertEqual(read([owner, joined], before: []).ids, ["partner"])
        XCTAssertEqual(read([owner, joined], before: ["partner"]).left, [])
        XCTAssertEqual(read([owner, left], before: ["partner"]).left, ["partner"])
        // Until taking them out worked, it is tried again.
        XCTAssertEqual(read([owner, left], before: ["partner"]).ids, ["partner"])
        XCTAssertEqual(read([owner, byLink], before: ["partner"]).ids, [])
        // Neither accepted nor waiting says nothing about leaving.
        var unclear = joined
        unclear.hasAccepted = false
        XCTAssertEqual(read([owner, unclear], before: ["partner"]).left, [])
        XCTAssertEqual(read([owner, unclear], before: ["partner"]).ids, ["partner"])
        XCTAssertEqual(read([owner, opening, left], before: ["partner"]).left, ["partner"])
    }

    func testANewZoneNeedsEverybodyGoneAndNoOpenInvitation() {
        func allLeft(_ participants: [Participant], before: [String] = [], was: Bool = false) -> Bool {
            InvitationLinkPlan.everybodyLeft(participants, joinedBefore: before, somebodyWasIn: was)
        }
        var left = byLink
        left.wasTaken = true
        XCTAssertTrue(allLeft([owner, left]), "iCloud says the place was taken")
        XCTAssertTrue(allLeft([owner, byLink], before: [byLink.id]), "this device saw them join")
        XCTAssertTrue(allLeft([owner], was: true), "their place has ended already")
        XCTAssertFalse(allLeft([owner]), "nobody has ever joined")
        XCTAssertFalse(allLeft([owner, byLink], was: true), "an invitation is open")
        XCTAssertFalse(allLeft([owner, left, byLink], was: true))
        XCTAssertFalse(allLeft([owner, joined], before: ["partner"], was: true))
        XCTAssertFalse(allLeft([owner, left, joined], was: true))
        // Invited by address: iCloud knows the account before anybody joins.
        var byAddress = left
        byAddress.hasOneTimeLink = false
        XCTAssertFalse(allLeft([owner, byAddress], was: true))
        // Neither accepted nor waiting says nothing about leaving.
        var unclear = left
        unclear.isWaiting = false
        XCTAssertFalse(allLeft([owner, unclear], before: [unclear.id], was: true))
    }
}
