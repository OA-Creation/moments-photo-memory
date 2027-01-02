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
        _ participants: [Participant], somebodyWasIn: Bool = false, link: InvitationLinkPlan.Link, ended: [String], line: UInt = #line
    ) {
        let plan = InvitationLinkPlan(for: participants, somebodyWasIn: somebodyWasIn)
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
        let left = Participant(id: "left", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true, wasTaken: true)
        // Their place stays until the share ends: it may be all that says so.
        check([owner, left], link: .needsNewShare, ended: [])
        check([owner, left, byLink], link: .needsNewShare, ended: ["guest"])
        check([owner, left, joined], link: .share, ended: ["left"])
    }

    /// One share is for one person: whoever comes next gets another.
    func testAShareSomebodyWasInLetsNobodyElseIn() {
        // Their place has ended already: only the owner's devices know.
        check([owner], somebodyWasIn: true, link: .needsNewShare, ended: [])
        // A link that another device made since ends, too.
        check([owner, byLink], somebodyWasIn: true, link: .needsNewShare, ended: ["guest"])
        check([owner, byAddress], somebodyWasIn: true, link: .needsNewShare, ended: ["by-email"])
        check([owner, joined, byLink], somebodyWasIn: true, link: .share, ended: ["guest"])
        // Neither in nor waiting: they may still be in, so nobody is put out.
        var unclear = joined
        unclear.hasAccepted = false
        check([owner, unclear], somebodyWasIn: true, link: .needsNewShare, ended: [])
        unclear.wasTaken = true
        check([owner, unclear], link: .needsNewShare, ended: [])
        // Invited by address: iCloud names the account before anybody joins.
        var named = byAddress
        named.wasTaken = true
        check([owner, named], link: .new, ended: ["by-email"])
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
}
