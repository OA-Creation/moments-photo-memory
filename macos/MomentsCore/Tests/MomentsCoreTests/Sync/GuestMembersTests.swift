import Foundation
import XCTest
@testable import MomentsCore

/// Who joined, on the owner's side, and joining and finding on the other,
/// against the fake iCloud of `GuestInvitationsTests`.
@MainActor
final class GuestMembersTests: XCTestCase {
    private let cloud = GuestInvitationsTests.Cloud()
    private let ledgers = GuestInvitationsTests.Ledgers()
    private var folder: URL!
    private var accountID = "_owner"
    private var changed: [String] = []
    private var firstPerson: (accountID: String, tripIDs: Set<String>)?
    private var firstFails = false
    private var beforeAnswer: (() -> Void)?
    private var clock = Date(timeIntervalSince1970: 1_770_000_000)
    private let host = GuestZoneIndex.Host(zoneOwnerName: "_host", accountID: "_host", since: Date(timeIntervalSince1970: 1))

    override func setUp() async throws { folder = SyncFixtures.temporaryFolder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func launch() -> GuestInvitations {
        GuestInvitations(account: { [unowned self] in
            GuestInvitations.Account(
                accountID: accountID, folder: folder.appendingPathComponent(accountID), cloud: cloud, ledgers: ledgers,
                register: { _ in }, ledgerChanged: { self.changed.append($0) },
                isFirst: { account in
                    self.beforeAnswer?()
                    return self.firstPerson?.accountID == account
                },
                addToFirst: { scope in
                    if self.firstFails { throw PeopleSharingProblem.notReady }
                    self.firstPerson?.tripIDs.formUnion(scope.sharedTripIDs)
                })
        }, now: { [unowned self] in
            clock += 1
            return clock
        })
    }

    private func invite(_ sharing: GuestInvitations, _ tripIDs: Set<String>) async throws -> String {
        guard case .guest(let id) = try await sharing.makeLink(tripIDs: tripIDs).person else { throw PeopleSharingProblem.refused }
        return id
    }

    private func ledger(_ id: String) throws -> GuestLedger { try XCTUnwrap(ledgers.rows[id] ?? nil) }
    private func index() throws -> GuestZoneIndex { try GuestZoneIndex.load(accountFolder: folder.appendingPathComponent("_owner")) }

    private func expect(_ expected: PeopleSharingProblem, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Must throw \(expected)", line: line)
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, expected, line: line) }
    }

    // MARK: The owner

    func testWhoJoinedIsNotedOnce() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        await sharing.readSeats()
        XCTAssertNil(try ledger(id).guestAccountID)

        cloud.open(id, as: "_guest")
        cloud.failsFrom = 0
        await sharing.readSeats()
        XCTAssertNil(try ledger(id).guestAccountID, "Offline nothing is guessed")

        cloud.failsFrom = nil
        await sharing.readSeats()
        XCTAssertEqual(try ledger(id).guestAccountID, "_guest")
        let person = try XCTUnwrap(sharing.people().first)
        XCTAssertEqual(person.state, .joined)
        XCTAssertEqual(person.accountID, "_guest")

        cloud.requests = 0
        changed = []
        await sharing.readSeats()
        XCTAssertEqual(cloud.requests, 0, "Known, iCloud is asked only when the share changed")
        cloud.failsFrom = 0
        let left = await sharing.readSeats(changed: [id])
        XCTAssertEqual(left, [id], "Asked about again")
        cloud.failsFrom = nil
        let none = await sharing.readSeats(changed: [id])
        XCTAssertEqual(none, [])
        XCTAssertEqual(cloud.requests, 2)
        XCTAssertEqual(changed, [])
    }

    func testAnAcceptedPlaceWithoutAnAccountWaits() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        cloud.open(id, as: "_guest")
        cloud.zones[id]?.share?.joinedAccountIDs = []
        await sharing.readSeats()
        XCTAssertNil(try ledger(id).guestAccountID)
        XCTAssertNotNil(cloud.zones[id])
    }

    func testAStrangerEndsTheZoneAtOnce() async throws {
        for known in [false, true] {
            let sharing = launch()
            let id = try await invite(sharing, ["kyoto"])
            if known {
                cloud.open(id, as: "_guest")
                await sharing.readSeats()
            }
            cloud.zones[id]?.share?.participants.append(GuestInvitationsTests.Cloud.person("second", accepted: true))
            cloud.open(id, as: "_guest")
            cloud.zones[id]?.share?.joinedAccountIDs = ["_guest", "_stranger"]
            await sharing.readSeats(changed: [id])
            XCTAssertNotNil(try ledger(id).closedAt)
            XCTAssertEqual(try ledger(id).everyoneEverIn, ["_guest", "_stranger"], "Nobody who was in is forgotten")
            XCTAssertEqual(try ledger(id).sharedTripIDs, [])
            XCTAssertNil(cloud.zones[id])
            XCTAssertEqual(try sharing.people(), [])
        }
    }

    /// The zone can't be deleted now: that is done after the next start.
    func testAStrangersZoneIsDeletedLaterToo() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        cloud.open(id, as: "_guest")
        cloud.zones[id]?.share?.joinedAccountIDs = ["_guest", "_stranger"]
        cloud.requests = 0
        cloud.failsFrom = 2
        await sharing.readSeats()
        XCTAssertNotNil(try ledger(id).closedAt)
        XCTAssertNotNil(cloud.zones[id])
        cloud.failsFrom = nil
        await launch().finishBegun()
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try index().begun, [])
    }

    /// Their last words may not be here yet (`GuestLeavingTests`).
    func testSomeoneWhoLeftKeepsTheZoneUntilItWasRead() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        cloud.open(id, as: "_guest")
        await sharing.readSeats()
        cloud.zones[id]?.share?.participants.removeLast()
        cloud.zones[id]?.share?.joinedAccountIDs = []
        await sharing.readSeats(changed: [id])
        XCTAssertNil(try ledger(id).closedAt)
        XCTAssertNotNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people().map(\.state), [.left])
    }

    func testTheSamePersonTwiceHasOneZoneWithAllChapters() async throws {
        let sharing = launch()
        let first = try await invite(sharing, ["kyoto"])
        cloud.open(first, as: "_guest")
        await sharing.readSeats()
        let second = try await invite(sharing, ["oslo"])
        cloud.open(second, as: "_guest")

        // The chapters come first, whatever happens to the rest.
        cloud.requests = 0
        cloud.failsFrom = 3
        await sharing.readSeats()
        XCTAssertEqual(try ledger(first).sharedTripIDs, ["kyoto", "oslo"])
        cloud.failsFrom = nil
        await sharing.finishBegun()
        XCTAssertNil(cloud.zones[second])
        XCTAssertNotNil(cloud.zones[first])
        XCTAssertEqual(try sharing.people().map(\.id), [.guest(first)])
        XCTAssertEqual(try sharing.people().map(\.tripIDs), [["kyoto", "oslo"]])
    }

    /// The owner changes the new zone's chapters while iCloud is asked.
    func testChaptersChangedMeanwhileCountAsTheyAreNow() async throws {
        for isFirst in [true, false] {
            let sharing = launch()
            var old: String?
            if isFirst { firstPerson = ("_guest", []) } else {
                firstPerson = nil
                old = try await invite(sharing, ["kyoto"])
                cloud.open(try XCTUnwrap(old), as: "_guest")
                await sharing.readSeats()
            }
            let new = try await invite(sharing, ["oslo", "bergen"])
            cloud.open(new, as: "_guest")
            var isDone = false
            let change: () -> Void = {
                guard !isDone else { return }
                isDone = true
                try? sharing.setTrip("bergen", shared: false, id: new)
                try? sharing.setTrip("lima", shared: true, id: new)
            }
            if isFirst { beforeAnswer = change } else {
                cloud.requests = 0
                cloud.during = { number in if number == 2 { change() } }
            }
            await sharing.readSeats()
            beforeAnswer = nil
            cloud.during = nil
            XCTAssertTrue(isDone)
            if let old { XCTAssertEqual(try ledger(old).sharedTripIDs, ["kyoto", "oslo", "lima"]) } else {
                XCTAssertEqual(firstPerson?.tripIDs, ["oslo", "lima"])
            }
            XCTAssertNil(cloud.zones[new])
        }
    }

    /// Their old zone no longer has them, so the new one is theirs.
    func testSomeoneWhoLeftAndJoinsAnewKeepsTheNewZone() async throws {
        let sharing = launch()
        let first = try await invite(sharing, ["kyoto"])
        cloud.open(first, as: "_guest")
        await sharing.readSeats()
        cloud.zones[first]?.share?.participants.removeLast()
        cloud.zones[first]?.share?.joinedAccountIDs = []
        let second = try await invite(sharing, ["oslo"])
        cloud.open(second, as: "_guest")
        await sharing.readSeats()
        XCTAssertEqual(try ledger(second).guestAccountID, "_guest")
        XCTAssertNil(try ledger(second).closedAt)
        XCTAssertNotNil(cloud.zones[second])
    }

    func testTheFirstPersonIsNotGivenASecondZone() async throws {
        firstPerson = ("_first", ["kyoto"])
        let sharing = launch()
        let id = try await invite(sharing, ["oslo"])
        cloud.open(id, as: "_first")
        firstFails = true
        await sharing.readSeats()
        XCTAssertNil(try ledger(id).guestAccountID, "Neither ended nor theirs until the chapters are kept")
        XCTAssertNotNil(cloud.zones[id])
        firstFails = false
        await sharing.readSeats()
        XCTAssertEqual(firstPerson?.tripIDs, ["kyoto", "oslo"])
        XCTAssertNil(cloud.zones[id])
        XCTAssertEqual(try sharing.people(), [])
    }

    func testAZoneThatIsGoneClosesOnlyWhenICloudSaysSo() async throws {
        let sharing = launch()
        let id = try await invite(sharing, ["kyoto"])
        let there = await sharing.zoneEnded(id: id)
        XCTAssertNil(there)
        cloud.zones[id] = nil
        cloud.failsFrom = 0
        let offline = await sharing.zoneEnded(id: id)
        XCTAssertEqual(offline, false)
        XCTAssertNil(try ledger(id).closedAt)
        cloud.failsFrom = nil
        let gone = await sharing.zoneEnded(id: id)
        XCTAssertEqual(gone, true)
        XCTAssertNotNil(try ledger(id).closedAt)
    }

    // MARK: The guest

    private func join(_ sharing: GuestInvitations, _ id: String, as host: GuestZoneIndex.Host? = nil) async throws {
        let host = host ?? self.host
        try await sharing.join(id: id, host: host) { [cloud] in
            if let problem = cloud.failsFrom.map({ _ in cloud.problem }) { throw problem }
            cloud.joined[id] = host
        }
    }

    func testJoiningIsKeptAndOfflineChangesNothing() async throws {
        let id = GuestZone.newID()
        cloud.failsFrom = 0
        await expect(.offline) { try await self.join(self.launch(), id) }
        XCTAssertEqual(try index().hosts, [:])
        XCTAssertEqual(try launch().people(), [])

        cloud.failsFrom = nil
        try await join(launch(), id)
        let person = try XCTUnwrap(launch().people().first)
        XCTAssertEqual(person, SharedPerson(id: .host(id), state: .joined, isMine: false, accountID: "_host", knowsTrips: false, since: host.since))

        // Another zone under the same ID is made up.
        let other = GuestZoneIndex.Host(zoneOwnerName: "_other")
        await expect(.refused) { try await self.join(self.launch(), id, as: other) }
        XCTAssertEqual(cloud.joined[id], host)
    }

    func testAnotherAccountMeanwhileNotesNothing() async throws {
        let sharing = launch(), id = GuestZone.newID()
        await expect(.changed) {
            try await sharing.join(id: id, host: self.host) { self.accountID = "_someone" }
        }
        XCTAssertEqual(try index().hosts, [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("_someone").path))
    }

    func testWhoseGuestOneWasIsNeverForgotten() async throws {
        let sharing = launch(), id = GuestZone.newID()
        try await join(sharing, id)
        let account = folder.appendingPathComponent("_owner")
        let there = await sharing.hostEnded(id: id)
        XCTAssertNil(there, "Still in iCloud")
        cloud.joined = [:]
        let gone = await sharing.hostEnded(id: id)
        XCTAssertEqual(gone, true)
        XCTAssertEqual(try sharing.people(), [])
        XCTAssertEqual(try index().everyHost, ["_host"])

        // The index is damaged: the zone's own folder still names its owner.
        let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
        try state.saveSettings(.init(zoneName: GuestZone.zoneName(for: id), role: .participant, zoneOwnerName: "_host"))
        for isDamaged in [true, false] {
            let file = GuestZoneIndex.fileURL(accountFolder: account)
            if isDamaged { try Data("broken".utf8).write(to: file) } else { try? FileManager.default.removeItem(at: file) }
            XCTAssertEqual(try index().everyHost, ["_host"])
            // Joined until iCloud says otherwise, so its chapters are waited for.
            XCTAssertEqual(try index().hosts[id]?.endedAt, nil)
            XCTAssertEqual(try sharing.people().map(\.id), [.host(id)])
            let settled = await sharing.hostEnded(id: id)
            XCTAssertEqual(settled, true)
            XCTAssertNotNil(try index().hosts[id]?.endedAt)
        }

        // Its folder is cleared, and still its chapters stay its owner's.
        state.setBase(SyncRecord(type: .trip, id: "hosts"), recordName: "Trip-hosts", systemFields: nil)
        try state.flushBases()
        try GuestZoneIndex.keepChapters(accountFolder: account)
        try state.reset()
        XCTAssertEqual(try index().hosts[id]?.chapters(id: id, accountFolder: account), ["hosts"])
        cloud.joined[id] = host
        try await launch().findZones(ownZoneWasRead: false)
        XCTAssertNil(try index().hosts[id]?.endedAt, "Joined again")
        XCTAssertEqual(try index().hosts[id]?.tripIDs, ["hosts"])

        // Records, and nothing says whose: not taken for nobody's.
        let nameless = GuestZone.newID()
        let other = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: nameless, owned: false))
        XCTAssertEqual(try index().nameless, [])
        other.setBase(SyncRecord(type: .trip, id: "theirs"), recordName: "Trip-theirs", systemFields: nil)
        try other.flushBases()
        XCTAssertEqual(try index().nameless, [nameless])
        XCTAssertThrowsError(try GuestZoneIndex.keepChapters(accountFolder: account), "It must not be cleared")
    }

    /// Today's share is left while iCloud is asked about a zone that ended.
    func testChaptersKeptWhileAZoneIsFoundEndedStayKept() async throws {
        let sharing = launch(), id = GuestZone.newID()
        try await join(sharing, id)
        let account: URL = folder.appendingPathComponent("_owner")
        let state = try SyncStateStore(folder: GuestZone.engineFolder(accountFolder: account, id: id, owned: false))
        state.setBase(SyncRecord(type: .trip, id: "hosts"), recordName: "Trip-hosts", systemFields: nil)
        try state.flushBases()
        cloud.joined = [:]
        cloud.during = { (_: Int) in
            try? GuestZoneIndex.keepChapters(accountFolder: account)
            try? state.reset()
        }
        let gone = await sharing.hostEnded(id: id)
        XCTAssertEqual(gone, true)
        XCTAssertNotNil(try index().hosts[id]?.endedAt)
        XCTAssertEqual(try index().hosts[id]?.chapters(id: id, accountFolder: account), ["hosts"])
    }

    // MARK: Both

    func testAnotherDevicesZonesAreFound() async throws {
        let sharing = launch(), theirs = GuestZone.newID(), mine = GuestZone.newID(), empty = GuestZone.newID()
        cloud.joined = [theirs: host, "not-a-zone": host]
        cloud.zones[mine] = .init(share: GuestShare(participants: [
            GuestInvitationsTests.Cloud.person("owner", isOwner: true, accepted: true),
            GuestInvitationsTests.Cloud.person("place", accepted: true),
        ], joinedAccountIDs: ["_guest"]))
        cloud.chapters[mine] = ["kyoto"]
        cloud.zones[empty] = .init(share: nil)

        try await sharing.findZones(ownZoneWasRead: false)
        XCTAssertEqual(try sharing.people().map(\.id), [.host(theirs)], "Its ledger may still be on the way")
        try await sharing.findZones(ownZoneWasRead: true)
        let person = try XCTUnwrap(sharing.people().first { $0.id == .guest(mine) })
        XCTAssertEqual(person, SharedPerson(id: .guest(mine), state: .joined, accountID: "_guest", tripIDs: ["kyoto"]))
        XCTAssertEqual(try sharing.people().count, 2)
        XCTAssertEqual(cloud.zones.count, 2, "Never deleted")
        XCTAssertEqual(try GuestInvitations.openZones(in: GuestInvitations.Account(
            accountID: "_owner", folder: folder.appendingPathComponent("_owner"), cloud: cloud, ledgers: ledgers,
            register: { _ in }, ledgerChanged: { _ in })).count, 0, "Never sent to")

        // Its ledger came: that is what counts now.
        ledgers.rows[mine] = GuestLedger(ownerAccountID: "_owner")
        XCTAssertEqual(try sharing.people().first { $0.id == .guest(mine) }?.tripIDs, [])
        accountID = "_someone"
        XCTAssertEqual(try sharing.people(), [])
    }

    func testAHalfMadeZoneOfThisDeviceIsNotAPerson() async throws {
        let sharing = launch()
        cloud.during = { [unowned self] number in
            guard number == 3 else { return }
            cloud.during = nil
            try? await sharing.findZones(ownZoneWasRead: true)
            XCTAssertEqual(try? sharing.people(), [])
        }
        _ = try await invite(sharing, ["kyoto"])
        XCTAssertEqual(try sharing.people().count, 1)
    }
}
