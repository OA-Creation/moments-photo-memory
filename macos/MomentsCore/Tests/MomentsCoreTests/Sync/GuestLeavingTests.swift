import Foundation
import XCTest
@testable import MomentsCore

/// Who left, and one person with two links, on the owner's devices, against the fake iCloud of `GuestInvitationsTests`.
@MainActor
final class GuestLeavingTests: XCTestCase {
    private typealias Cloud = GuestInvitationsTests.Cloud
    private let cloud = GuestInvitationsTests.Cloud()
    private var ledgers = GuestInvitationsTests.Ledgers()
    private var folder: URL!
    private var accountID = "_owner"
    /// What the engine was told, in order.
    private var steps: [String] = []
    private var read: String?
    private var clock = Date(timeIntervalSince1970: 1_770_000_000)

    override func setUp() async throws { folder = SyncFixtures.temporaryFolder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// `device` has a disk of its own; without another one it is a restart.
    private func launch(_ device: String = "mac", ledgers: GuestInvitationsTests.Ledgers? = nil) -> GuestInvitations {
        let ledgers = ledgers ?? self.ledgers
        return GuestInvitations(account: { [unowned self] in
            var account = GuestInvitations.Account(
                accountID: accountID, folder: self.account(device), cloud: cloud, ledgers: ledgers,
                register: { self.steps.append("sync \($0)") }, ledgerChanged: { _ in })
            account.stopSyncing = { self.steps.append("stop \($0)") }
            account.holdSends = { id, isHeld in self.steps.append("\(isHeld ? "hold" : "send") \(id)") }
            account.lastWholeRead = { _ in self.read }
            account.readAgain = { self.steps.append("read") }
            return account
        }, now: { [unowned self] in
            clock += 1
            return clock
        })
    }

    private func account(_ device: String = "mac") -> URL { folder.appendingPathComponent(device).appendingPathComponent(accountID) }
    private func ledger(_ id: String) throws -> GuestLedger { try XCTUnwrap(ledgers.rows[id] ?? nil) }

    private func invite(_ sharing: GuestInvitations, _ tripIDs: Set<String>, opened guest: String? = nil) async throws -> String {
        guard case .guest(let id) = try await sharing.makeLink(tripIDs: tripIDs).person else { throw PeopleSharingProblem.refused }
        if let guest {
            cloud.open(id, as: guest)
            await sharing.readSeats()
        }
        return id
    }

    private func leaves(_ id: String) {
        cloud.zones[id]?.share?.participants[1] = Cloud.person("place-\(id)", accepted: false)
        cloud.zones[id]?.share?.joinedAccountIDs = []
    }

    private func expect(_ expected: PeopleSharingProblem, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Must throw \(expected)", line: line)
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, expected, line: line) }
    }

    // MARK: Who left

    func testWhoLeftIsShownAndTheirZoneGoesOnceItWasRead() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        leaves(id)
        (steps, read) = ([], "1")
        var again = await sharing.readSeats(changed: [id])
        XCTAssertEqual(again, [id])
        XCTAssertEqual(steps, ["hold \(id)", "read"])
        XCTAssertEqual(try sharing.people().map(\.state), [.left])
        XCTAssertThrowsError(try sharing.setTrip("oslo", shared: true, id: id), "Nothing new for them")

        // The read broke off, or none came since.
        for reads in ["1", nil] {
            read = reads
            again = await sharing.readSeats(changed: [id])
            XCTAssertEqual(again, [id])
            XCTAssertNotNil(cloud.zones[id])
        }
        read = "2"
        again = await sharing.readSeats(changed: [id])
        XCTAssertEqual(again, [])
        XCTAssertNil(cloud.zones[id])
        let next = launch()
        let person = try XCTUnwrap(next.people().first)
        XCTAssertEqual(person.state, .left)
        XCTAssertEqual(person.accountID, "_guest")
        XCTAssertEqual(person.tripIDs, ["kyoto"], "For the next link")
        await expect(.changed) { try await next.stop(id: id) }
    }

    func testANewLinkIsANewZoneWithTheSameChapters() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto", "oslo"], opened: "_guest")
        await expect(.changed) { _ = try await sharing.newLink(id: id) }
        leaves(id)
        await sharing.readSeats(changed: [id])
        cloud.failsFrom = 0
        await expect(.offline) { _ = try await sharing.newLink(id: id) }
        XCTAssertEqual(try sharing.people().map(\.state), [.left])
        cloud.failsFrom = nil
        let link = try await sharing.newLink(id: id)
        XCTAssertNotEqual(link.person, .guest(id))
        let people = try sharing.people()
        XCTAssertEqual(people.map(\.id), [link.person])
        XCTAssertEqual(people.first?.tripIDs, ["kyoto", "oslo"])
        await expect(.changed) { _ = try await sharing.newLink(id: id) }
        await expect(.changed) { _ = try await sharing.linkAgain(id: id) }
    }

    func testWhoIsBackAfterAllGoesOn() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        leaves(id)
        await sharing.readSeats(changed: [id])
        cloud.open(id, as: "_guest")
        steps = []
        await sharing.readSeats(changed: [id])
        XCTAssertEqual(steps, ["send \(id)"])
        XCTAssertEqual(try sharing.people().map(\.state), [.joined])
        XCTAssertNoThrow(try sharing.setTrip("oslo", shared: true, id: id))
    }

    // MARK: One person, two links

    /// Each device finds the other link first; then their ledgers meet.
    func testTwoDevicesKeepTheSameZone() async throws {
        for firstSeen in 0...1 {
            cloud.zones = [:]
            ledgers = .init()
            let maker = launch()
            let ids = [try await invite(maker, ["kyoto"]), try await invite(maker, ["oslo"])]
            let other = GuestInvitationsTests.Ledgers()
            other.rows = ledgers.rows
            let mac = launch(), second = launch("second", ledgers: other)
            cloud.open(ids[firstSeen], as: "_guest")
            await mac.readSeats()
            cloud.open(ids[1 - firstSeen], as: "_guest")
            // The second device saw only the other link so far.
            let hidden = cloud.zones[ids[firstSeen]]
            cloud.zones[ids[firstSeen]]?.share?.joinedAccountIDs = []
            cloud.zones[ids[firstSeen]]?.share?.participants[1] = Cloud.person("place", accepted: false)
            await second.readSeats()
            cloud.zones[ids[firstSeen]] = hidden
            for _ in 0..<2 {
                for (id, row) in other.rows { if let row { try ledgers.save(row, id: id) } }
                for (id, row) in ledgers.rows { if let row { try other.save(row, id: id) } }
                await mac.readSeats()
                await second.readSeats()
            }
            XCTAssertEqual(Set(cloud.zones.keys), [ids[0]], "The one made first, whoever saw what")
            XCTAssertEqual(try ledger(ids[0]).sharedTripIDs, ["kyoto", "oslo"])
            for device in [mac, second] { XCTAssertEqual(try device.people().map(\.id), [.guest(ids[0])]) }
        }
    }

    /// The later decision about a chapter counts, in either zone.
    func testAChapterTakenBackLaterStaysOut() async throws {
        let sharing = launch()
        let first = try await invite(sharing, ["kyoto", "lima"], opened: "_guest")
        let second = try await invite(sharing, ["kyoto", "oslo"])
        try sharing.setTrip("kyoto", shared: false, id: first)
        try sharing.setTrip("lima", shared: true, id: second)
        try sharing.setTrip("lima", shared: false, id: second)
        cloud.open(second, as: "_guest")
        await sharing.readSeats()
        XCTAssertEqual(try ledger(first).sharedTripIDs, ["oslo"])
        XCTAssertNil(cloud.zones[second])

        var mine = OwnerSharingScopeLedger(shareEpoch: 7), theirs = OwnerSharingScopeLedger()
        mine.record(tripIDs: ["a", "b"], shared: true, at: Date(timeIntervalSince1970: 1))
        mine.record(tripID: "c", shared: false, at: Date(timeIntervalSince1970: 9))
        theirs.record(tripIDs: ["a", "c", "d"], shared: true, at: Date(timeIntervalSince1970: 2))
        theirs.record(tripID: "a", shared: false, at: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(mine.changes(joining: theirs), ["a": false, "d": true])
    }

    func testTheLedgerRemembersWhoLeftOnEveryDevice() throws {
        let at = Date(timeIntervalSince1970: 5)
        var left = GuestLedger(), known = GuestLedger()
        left.join(accountID: "_guest", at: at)
        known = left
        left.leave(at: at)
        known.close(at: at + 1)
        var merged = GuestLedger.merge(known, left)
        XCTAssertEqual(merged, .merge(left, known))
        XCTAssertEqual(merged.leftAt, at)
        merged.renew(at: at + 2)
        XCTAssertEqual(GuestLedger.merge(left, merged).renewedAt, at + 2)
        let copy = try JSONDecoder().decode(GuestLedger.self, from: JSONEncoder().encode(merged))
        XCTAssertEqual(copy, merged)
    }
}
