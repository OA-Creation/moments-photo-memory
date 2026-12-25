import Foundation
import XCTest
@testable import MomentsCore

/// Stopping with one person, and withdrawing a link, on the owner's devices, against the fake iCloud of `GuestInvitationsTests`.
@MainActor
final class GuestEndingsTests: XCTestCase {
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
            account.wasReadWhileHeld = { _ in self.read != nil }
            account.readAgain = { _ in self.steps.append("read") }
            return account
        }, now: { [unowned self] in
            clock += 1
            return clock
        })
    }

    private func account(_ device: String = "mac") -> URL { folder.appendingPathComponent(device).appendingPathComponent(accountID) }
    private func ledger(_ id: String) throws -> GuestLedger { try XCTUnwrap(ledgers.rows[id] ?? nil) }
    private func endings() throws -> [String: GuestZoneIndex.Ending] { try GuestZoneIndex.load(accountFolder: account()).endings }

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

    // MARK: Stopping

    func testStoppingEndsOneZoneAndNoOther() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        let other = try await invite(sharing, ["kyoto"], opened: "_other")
        let mine = GuestZone.engineFolder(accountFolder: account(), id: id, owned: true)
        let theirs = GuestZone.engineFolder(accountFolder: account(), id: other, owned: true)
        for folder in [mine, theirs] { try SyncStateStore(folder: folder).savePending(SyncPendingQueue()) }
        let before = try ledger(other)
        steps = []
        cloud.requests = 0
        cloud.during = { [unowned self] number in
            guard number == 2 else { return }
            XCTAssertEqual(steps, ["stop \(id)"], "Nothing is sent while the zone goes")
            XCTAssertNil((ledgers.rows[id] ?? nil)?.closedAt, "iCloud first")
        }
        try await sharing.stop(id: id)
        XCTAssertNil(cloud.zones[id])
        XCTAssertNotNil(try ledger(id).closedAt)
        XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest"])
        XCTAssertEqual(try endings(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertEqual(try sharing.people().map(\.id), [.guest(other)])

        XCTAssertNotNil(cloud.zones[other])
        XCTAssertEqual(try ledger(other), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: theirs.path))
        XCTAssertEqual(steps, ["stop \(id)"])
        await expect(.changed) { try await sharing.stop(id: id) }
    }

    /// What was made for a zone may go once it is over for good, not before.
    func testOnlyAZoneThatIsOverForGoodCountsAsClosed() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest"), unused = try await invite(sharing, ["kyoto"])
        _ = try await invite(sharing, ["kyoto"], opened: "_other")
        XCTAssertEqual(sharing.closedOwnZones(), [])

        (cloud.requests, cloud.failsFrom) = (0, 1)
        await expect(.offline) { try await sharing.stop(id: id) }
        await expect(.offline) { try await sharing.withdraw(id: unused) }
        XCTAssertEqual(sharing.closedOwnZones(), [], "Both go on")
        cloud.failsFrom = nil
        cloud.during = { [unowned self] _ in XCTAssertEqual(sharing.closedOwnZones(), [], "iCloud first") }
        try await sharing.stop(id: id)
        cloud.during = nil
        XCTAssertEqual(sharing.closedOwnZones(), [id])
        try await sharing.withdraw(id: unused)
        XCTAssertEqual(launch().closedOwnZones(), [id, unused], "Also after a restart")

        // Still noted as ending; a ledger that can't be read; another account.
        var index = try GuestZoneIndex.load(accountFolder: account())
        index.endings[unused] = .init(isWithdrawal: true)
        try index.save(accountFolder: account())
        XCTAssertEqual(sharing.closedOwnZones(), [id])
        ledgers.rows[id] = .some(nil)
        XCTAssertEqual(sharing.closedOwnZones(), [])
        accountID = "_somebody"
        XCTAssertEqual(sharing.closedOwnZones(), [])
    }

    func testOfflineOrRefusedNothingChanges() async throws {
        for problem in [PeopleSharingProblem.offline, .refused] {
            for request in 1...2 {
                let sharing = launch()
                let id = try await invite(sharing, ["kyoto"], opened: "_guest")
                let before = try ledger(id)
                (cloud.requests, cloud.failsFrom, cloud.problem, steps) = (0, request, problem, [])
                await expect(problem) { try await sharing.stop(id: id) }
                XCTAssertEqual(try ledger(id), before)
                XCTAssertEqual(try sharing.people().map(\.state), [.joined])
                XCTAssertEqual(steps, ["stop \(id)", "sync \(id)"], "It syncs on")
                cloud.failsFrom = nil
                await launch().finishStopping()
                XCTAssertNotNil(cloud.zones[id], "The person was told that it is still shared")
                XCTAssertEqual(try endings(), [:])
                try await sharing.stop(id: id)
            }
        }
    }

    /// iCloud deleted the zone and the answer was lost.
    func testALostAnswerIsFoundOut() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        (cloud.requests, cloud.failsFrom, cloud.answersLost) = (0, 2, true)
        await expect(.offline) { try await sharing.stop(id: id) }
        XCTAssertNil(cloud.zones[id])
        (cloud.failsFrom, cloud.answersLost) = (nil, false)
        // The engine hears of it, or the person asks again.
        let settled = await launch("mac").zoneEnded(id: id)
        XCTAssertEqual(settled, true)
        XCTAssertNil(cloud.zones[id], "Never made again")
        XCTAssertEqual(try sharing.people(), [])
    }

    /// Once a zone is gone only this device knows who was in it.
    func testALostAnswerForgetsNobody() async throws {
        for (hasLedger, asksAgain) in [(false, false), (false, true), (true, false), (true, true)] {
            let sharing = launch(), id: String
            if hasLedger {
                id = try await invite(sharing, ["kyoto"])
                cloud.open(id, as: "_guest")
            } else {
                id = GuestZone.newID()
                cloud.zones[id] = .init(share: GuestShare(
                    participants: [Cloud.person("place", accepted: true)], joinedAccountIDs: ["_guest"]))
                try await sharing.findZones(ownZoneWasRead: true)
            }
            (cloud.requests, cloud.failsFrom, cloud.answersLost) = (0, 2, true)
            await expect(.offline) { try await sharing.stop(id: id) }
            XCTAssertNil(cloud.zones[id])
            (cloud.failsFrom, cloud.answersLost) = (nil, false)
            if asksAgain { try await sharing.stop(id: id) } else { await launch().finishStopping() }
            XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest"])
            XCTAssertNotNil(try ledger(id).closedAt)
            XCTAssertEqual(try endings(), [:])
            XCTAssertEqual(try sharing.people(), [])
        }
    }

    /// The deletion failed, and they left before the next try.
    func testWhoWasSeenIsRememberedUntilALedgerNamesThem() async throws {
        let id = GuestZone.newID(), sharing = launch()
        cloud.zones[id] = .init(share: GuestShare(
            participants: [Cloud.person("place", accepted: true)], joinedAccountIDs: ["_guest"]))
        try await sharing.findZones(ownZoneWasRead: true)
        (cloud.requests, cloud.failsFrom) = (0, 2)
        await expect(.offline) { try await sharing.stop(id: id) }
        cloud.failsFrom = nil
        await sharing.finishStopping()
        XCTAssertNotNil(cloud.zones[id])
        cloud.zones[id]?.share = GuestShare(participants: [])
        try await sharing.stop(id: id)
        XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest"])
        XCTAssertEqual(try endings(), [:])
    }

    /// The zone is gone for certain, but its ledger can't be read.
    func testALostAnswerWithAnUnreadableLedgerStaysClosing() async throws {
        let id = GuestZone.newID(), sharing = launch()
        cloud.zones[id] = .init(share: GuestShare(participants: [], joinedAccountIDs: ["_guest"]))
        ledgers.rows[id] = .some(nil)
        (cloud.requests, cloud.failsFrom, cloud.answersLost) = (0, 2, true)
        await expect(.offline) { try await sharing.stop(id: id) }
        cloud.failsFrom = nil
        await sharing.finishStopping()
        XCTAssertEqual(try sharing.people().map(\.state), [.closing])
        // Asked again offline, and then online.
        cloud.failsFrom = 0
        await expect(.offline) { try await sharing.stop(id: id) }
        cloud.failsFrom = nil
        await sharing.finishStopping()
        XCTAssertEqual(try sharing.people().map(\.state), [.closing])
        XCTAssertEqual(try endings()[id]?.accountIDs, ["_guest"])
        XCTAssertEqual(try GuestInvitations.openZones(in: XCTUnwrap(sharing.account())).count, 0)
    }

    /// The app is ended while iCloud is asked: it is asked again, and until
    /// then nothing is sent to the zone.
    func testARestartGoesOnStopping() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        let stopped = expectation(description: "asked")
        cloud.requests = 0
        cloud.during = { number in
            guard number == 2 else { return }
            stopped.fulfill()
            try? await Task.sleep(for: .seconds(3600))
        }
        let work = Task { try? await sharing.stop(id: id) }
        await fulfillment(of: [stopped], timeout: 5)
        cloud.during = nil

        let next = launch()
        XCTAssertEqual(try next.people().map(\.state), [.closing])
        let current = try XCTUnwrap(next.account())
        XCTAssertEqual(try GuestInvitations.openZones(in: current).count, 0)
        XCTAssertThrowsError(try next.setTrip("oslo", shared: true, id: id))
        cloud.failsFrom = 0
        await next.finishStopping()
        XCTAssertEqual(try next.people().map(\.state), [.closing], "Offline it waits")
        cloud.failsFrom = nil
        await next.finishStopping()
        XCTAssertNil(cloud.zones[id])
        XCTAssertNotNil(try ledger(id).closedAt)
        XCTAssertEqual(try next.people(), [])
        XCTAssertEqual(try endings(), [:])
        work.cancel()
    }

    func testAFullDiskIsNotTakenForStopped() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        ledgers.failsToSave = true
        try await sharing.stop(id: id)
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people().map(\.state), [.closing])
        ledgers.failsToSave = false
        await launch().finishStopping()
        XCTAssertEqual(try launch().people(), [])
        XCTAssertNotNil(try ledger(id).closedAt)
    }

    func testAnotherAccountMeanwhileIsLeftAlone() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"], opened: "_guest")
        (cloud.requests, cloud.failsFrom, steps) = (0, 2, [])
        cloud.during = { [unowned self] number in if number == 2 { accountID = "_someone" } }
        await expect(.changed) { try await sharing.stop(id: id) }
        XCTAssertEqual(steps, ["stop \(id)"], "Not registered with the other account")
        await sharing.finishStopping()
        XCTAssertNotNil(cloud.zones[id])
        (cloud.during, cloud.failsFrom, accountID) = (nil, nil, "_owner")
        await sharing.finishStopping()
        XCTAssertNil(cloud.zones[id], "What was asked for is done once the account is back")
    }

    func testAZoneWithoutALedgerCanBeStopped() async throws {
        let id = GuestZone.newID()
        cloud.zones[id] = .init(share: GuestShare(participants: [
            Cloud.person("owner", isOwner: true, accepted: true), Cloud.person("place", accepted: true),
        ], joinedAccountIDs: ["_guest"]))
        let sharing = launch()
        await expect(.changed) { try await sharing.stop(id: GuestZone.newID()) }
        try await sharing.findZones(ownZoneWasRead: true)
        cloud.requests = 0
        cloud.failsFrom = 2
        await expect(.offline) { try await sharing.stop(id: id) }
        XCTAssertEqual(steps, ["stop \(id)"], "Never sent to")
        XCTAssertNil(ledgers.rows[id])
        cloud.failsFrom = nil
        try await sharing.stop(id: id)
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest"], "What they made is never taken for the partner's")
        XCTAssertNotNil(try ledger(id).closedAt)
        XCTAssertEqual(try sharing.people(), [])
    }

    func testAnUnreadableLedgerIsNotWrittenOver() async throws {
        let id = GuestZone.newID()
        cloud.zones[id] = .init(share: GuestShare(participants: [], joinedAccountIDs: ["_guest"]))
        ledgers.rows[id] = .some(nil)
        let sharing = launch()
        try await sharing.stop(id: id)
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people(), [SharedPerson(id: .guest(id), state: .closing, knowsTrips: false)])
        try await sharing.stop(id: id)
        XCTAssertEqual(ledgers.rows[id], .some(nil))
        // Another device's copy, or an update, can be read.
        ledgers.rows[id] = GuestLedger()
        await sharing.finishStopping()
        XCTAssertNotNil(try ledger(id).closedAt)
        XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest"])
    }

    /// One device stops, the other was offline.
    func testTheOtherDeviceClosesToo() async throws {
        let mac = launch(), phone = launch("phone")
        let id = try await invite(mac, ["kyoto"], opened: "_guest")
        XCTAssertEqual(try phone.people().map(\.state), [.joined])
        let old = GuestInvitationsTests.Ledgers()
        old.rows = ledgers.rows
        try await mac.stop(id: id)
        let late = launch("phone", ledgers: old)
        let settled = await late.zoneEnded(id: id)
        XCTAssertEqual(settled, true)
        XCTAssertEqual(try late.people(), [], "Stopped, not left")
        XCTAssertTrue(cloud.zones.isEmpty)
    }

    // MARK: Withdrawing

    func testALinkIsWithdrawn() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        try await sharing.withdraw(id: id)
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people(), [])
    }

    func testWhoJustJoinedStays() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        cloud.open(id, as: "_guest")
        await expect(.changed) { try await sharing.withdraw(id: id) }
        XCTAssertNotNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people().map(\.state), [.joined])
        await sharing.finishStopping()
        XCTAssertNotNil(cloud.zones[id])
        XCTAssertEqual(try endings(), [:])
    }

    /// The app ended before the link was taken back, and it was opened then.
    func testWhoJoinedBeforeTheNextStartStays() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        cloud.requests = 0
        cloud.during = { [unowned self] number in if number == 2 { accountID = "_someone" } }
        cloud.failsFrom = 2
        await expect(.changed) { try await sharing.withdraw(id: id) }
        (cloud.during, cloud.failsFrom, accountID, steps) = (nil, nil, "_owner", [])
        XCTAssertEqual(try sharing.people().map(\.state), [.closing])
        cloud.open(id, as: "_guest")
        let next = launch()
        await next.finishStopping()
        XCTAssertNotNil(cloud.zones[id])
        XCTAssertEqual(try ledger(id).guestAccountID, "_guest")
        XCTAssertEqual(try next.people().map(\.state), [.joined])
        XCTAssertEqual(steps.first, "sync \(id)")
        await next.finishStopping()
        XCTAssertEqual(try endings(), [:])
    }

    /// A sync asks about the zone just then: the button waits for it.
    func testStoppingWaitsForAStepThatRuns() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        let asked = expectation(description: "asked")
        cloud.requests = 0
        cloud.during = { number in
            guard number == 1 else { return }
            asked.fulfill()
            try? await Task.sleep(for: .milliseconds(200))
        }
        async let seats: Set<String> = sharing.readSeats()
        await fulfillment(of: [asked], timeout: 5)
        try await sharing.withdraw(id: id)
        _ = await seats
        XCTAssertNil(cloud.zones[id])
    }
}
