import XCTest
@testable import MomentsCore

final class GuestZoneTests: XCTestCase {
    private typealias Participant = InvitationLinkPlan.Participant
    private let owner = Participant(id: "owner", isOwner: true, hasAccepted: true, isWaiting: false, hasOneTimeLink: false)
    private let waiting = Participant(id: "guest", isOwner: false, hasAccepted: false, isWaiting: true, hasOneTimeLink: true)
    private let joined = Participant(id: "guest", isOwner: false, hasAccepted: true, isWaiting: false, hasOneTimeLink: true)

    func testOnlyAGuestZonesNameIsRead() {
        let id = GuestZone.newID()
        XCTAssertEqual(GuestZone.id(fromZoneName: GuestZone.zoneName(for: id)), id)
        for name in ["moments-shared", "moments-own", "moments-circle-" + id, "moments-with-", "moments-with-moments-shared", "moments-with-" + id.uppercased()] {
            XCTAssertNil(GuestZone.id(fromZoneName: name), name)
        }
    }

    func testAZoneHasOneGuestForLife() {
        var ledger = GuestLedger()
        XCTAssertEqual(GuestSeat(participants: [owner], joinedAccountIDs: [], ledger: ledger), .new)
        XCTAssertEqual(GuestSeat(participants: [owner, waiting], joinedAccountIDs: [], ledger: ledger), .waiting(participantID: "guest"))
        // This device never heard who joined and left; iCloud names them.
        var used = waiting
        used.wasTaken = true
        XCTAssertEqual(GuestSeat(participants: [owner, used], joinedAccountIDs: [], ledger: ledger), .closed)
        XCTAssertTrue(ledger.join(accountID: "a", at: SyncFixtures.t0))
        XCTAssertFalse(ledger.join(accountID: "b", at: SyncFixtures.t0))
        XCTAssertEqual(GuestSeat(participants: [owner, joined], joinedAccountIDs: ["a"], ledger: ledger), .taken)
        // Somebody else came in by a used link, or two people are in.
        XCTAssertEqual(GuestSeat(participants: [owner, joined], joinedAccountIDs: ["b"], ledger: ledger), .closed)
        XCTAssertEqual(GuestSeat(participants: [owner, joined, joined], joinedAccountIDs: ["a"], ledger: ledger), .closed)
        // Left: CloudKit shows them waiting again, with the used link.
        XCTAssertEqual(GuestSeat(participants: [owner, waiting], joinedAccountIDs: [], ledger: ledger), .closed)
        XCTAssertEqual(GuestSeat(participants: [owner], joinedAccountIDs: [], ledger: ledger), .closed)
        ledger.close(at: SyncFixtures.at(5))
        XCTAssertEqual(GuestSeat(participants: [owner, joined], joinedAccountIDs: ["a"], ledger: ledger), .closed)
        XCTAssertFalse(ledger.join(accountID: "a", at: SyncFixtures.at(6)))
    }

    func testTwoOfTheOwnersDevicesAgreeOnALedger() throws {
        var mac = GuestLedger(), phone = GuestLedger()
        mac.join(accountID: "a", at: SyncFixtures.at(1))
        mac.scope.record(tripID: "kyoto", shared: true, at: SyncFixtures.at(1))
        phone.scope.record(tripID: "summer", shared: true, at: SyncFixtures.at(2))
        XCTAssertEqual(GuestLedger.merge(mac, phone), GuestLedger.merge(phone, mac))
        XCTAssertEqual(GuestLedger.merge(mac, phone).sharedTripIDs, ["kyoto", "summer"])

        // Each device saw another person join: the zone is over.
        var other = GuestLedger()
        other.join(accountID: "b", at: SyncFixtures.at(4))
        for merged in [GuestLedger.merge(mac, other), GuestLedger.merge(other, mac)] {
            XCTAssertEqual(merged.guestAccountID, "a")
            XCTAssertNotNil(merged.closedAt)
        }

        // One device notes the join and the other closes at the same moment.
        var closing = GuestLedger()
        closing.close(at: SyncFixtures.at(1))
        for var merged in [GuestLedger.merge(mac, closing), GuestLedger.merge(closing, mac)] {
            XCTAssertEqual(merged.closedAt, SyncFixtures.at(1))
            XCTAssertFalse(merged.join(accountID: "a", at: SyncFixtures.at(2)))
        }

        // Through the own zone's merge, on both sides of a conflict.
        phone.close(at: SyncFixtures.at(3))
        func row(_ ledger: GuestLedger, at seconds: Double) -> SyncRecord {
            var record = SyncRecord(type: .peopleGroup, id: "moments.decision:" + GuestZone.decisionKey(for: "x"))
            record.set("memberPersonIDs", SyncMerger.encodeGuestLedger(ledger))
            record.set("updatedAt", SyncFixtures.at(seconds))
            return record
        }
        for (local, server) in [(row(mac, at: 9), row(phone, at: 3)), (row(phone, at: 3), row(mac, at: 9))] {
            let merged = SyncMerger.merge(base: nil, local: local, server: server).merged
            var ledger = try XCTUnwrap(SyncMerger.decodeGuestLedger(merged.string("memberPersonIDs")))
            XCTAssertEqual(ledger.guestAccountID, "a")
            XCTAssertNotNil(ledger.closedAt)
            XCTAssertEqual(ledger.sharedTripIDs, [])
            // Closed for good, also for the person who had joined.
            XCTAssertFalse(ledger.join(accountID: "a", at: SyncFixtures.at(20)))
            XCTAssertFalse(ledger.join(accountID: "b", at: SyncFixtures.at(20)))
        }
    }
}
