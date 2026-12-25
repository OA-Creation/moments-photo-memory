import XCTest
@testable import MomentsCore

final class InvitationPlanTests: XCTestCase {
    private typealias Participant = InvitationPlan.Participant

    private let owner = Participant(id: "owner", isOwner: true, hasAccepted: true, isWaiting: false, addresses: [])
    private let joined = Participant(id: "partner", isOwner: false, hasAccepted: true, isWaiting: false, addresses: [])
    private let her = InvitationAddress.email("her@example.com")

    private func waiting(_ id: String, _ addresses: InvitationAddress...) -> Participant {
        Participant(id: id, isOwner: false, hasAccepted: false, isWaiting: true, addresses: addresses)
    }

    private func check(
        _ participants: [Participant], _ address: InvitationAddress?, step: InvitationPlan.Step, ended: [String], line: UInt = #line
    ) {
        let plan = InvitationPlan(for: participants, address: address)
        XCTAssertEqual(plan.step, step, line: line)
        XCTAssertEqual(plan.ended, ended, line: line)
    }

    func testReadsAnEmailAddressAsTyped() {
        for typed in ["her@example.com", "  Her@Example.com\n", "her＠example．com"] {
            XCTAssertEqual(InvitationAddress(typed), .email("her@example.com"), typed)
        }
        XCTAssertEqual(InvitationAddress("a.b+c@mail.example.org"), .email("a.b+c@mail.example.org"))
        for typed in ["", " ", "her", "her@", "@example.com", "her@example", "her@.com", "her@example.", "a@b@example.com", "a b@example.com",
                      "a@example.com, b@example.com", "Her <her@example.com>"] {
            XCTAssertNil(InvitationAddress(typed), typed)
        }
    }

    func testReadsAPhoneNumberOnlyWithItsCountryCode() {
        for typed in ["+15555550100", "+1 (555) 555-0100", "001 555 555 0100", "＋１５５５５５５０１００", "\u{202A}+1 555‑555‑0100\u{202C}"] {
            XCTAssertEqual(InvitationAddress(typed), .phone("+15555550100"), typed)
        }
        for typed in ["5555550100", "0555 550100", "+", "+12345", "+0155555501", "+1555555010012345", "+1555CALLNOW"] {
            XCTAssertNil(InvitationAddress(typed), typed)
        }
    }

    func testAnAddressNeverPrintsItself() {
        for address in [her, .phone("+15555550100")] {
            var dumped = ""
            dump(address, to: &dumped)
            for text in ["\(address)", String(reflecting: address), "\([address])", dumped] {
                XCTAssertFalse(text.contains("example.com") || text.contains("5555"), text)
            }
        }
    }

    func testTheFirstInvitationNeedsAnAddress() {
        check([owner], nil, step: .needsAddress, ended: [])
        check([owner], her, step: .name, ended: [])
    }

    func testSendingAgainKeepsTheInvitation() {
        check([owner, waiting("a", her)], nil, step: .sendAgain, ended: [])
        check([owner, waiting("a", her)], her, step: .sendAgain, ended: [])
        // Invited by an earlier version, in the system panel.
        check([owner, waiting("a")], nil, step: .sendAgain, ended: [])
    }

    func testOnlyOneInvitationStaysOpen() {
        let other = InvitationAddress.phone("+15555550100")
        check([owner, waiting("a", her)], other, step: .name, ended: ["a"])
        check([owner, waiting("a", her), waiting("b", other)], other, step: .sendAgain, ended: ["a"])
        // Whom of two "again" means is not known, so it asks.
        check([owner, waiting("a", her), waiting("b", other)], nil, step: .needsAddress, ended: [])
    }

    func testOnceSomeoneJoinedNobodyElseCan() {
        check([owner, joined], her, step: .alreadyJoined, ended: [])
        check([owner, waiting("a", her), joined], her, step: .alreadyJoined, ended: ["a"])
        check([owner, joined], nil, step: .alreadyJoined, ended: [])
    }

    func testSomeoneWhoLeftIsInvitedAnew() {
        let left = Participant(id: "left", isOwner: false, hasAccepted: false, isWaiting: false, addresses: [her])
        check([owner, left], her, step: .name, ended: ["left"])
        check([owner, left], nil, step: .needsAddress, ended: [])
        check([owner, left, waiting("a", her)], nil, step: .sendAgain, ended: ["left"])
    }
}
