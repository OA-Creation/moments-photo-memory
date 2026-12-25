import Foundation
import XCTest
@testable import MomentsCore

/// The owner's side of a guest zone until somebody joins, against a fake
/// iCloud that can stop answering at any request, and with restarts.
@MainActor
final class GuestInvitationsTests: XCTestCase {
    final class Cloud: GuestZoneCloud {
        struct Zone {
            var share: GuestShare?
        }
        var zones: [String: Zone] = [:]
        var requests = 0
        /// Requests from this one on fail; `answersLost`: they are done all the same.
        var failsFrom: Int?
        var answersLost = false
        var problem = PeopleSharingProblem.offline
        /// Called in the middle of each request.
        var during: ((Int) async -> Void)?

        private func request<Answer>(_ work: () -> Answer) async throws -> Answer {
            requests += 1
            let number = requests
            await during?(number)
            let fails = failsFrom.map { number >= $0 } ?? false
            if fails, !answersLost { throw problem }
            let answer = work()
            if fails { throw problem }
            return answer
        }

        func makeZone(id: String) async throws { try await request { zones[id] = zones[id] ?? Zone() } }
        func makeShare(id: String) async throws {
            try await request { zones[id]?.share = GuestShare(participants: [Self.person("owner", isOwner: true, accepted: true)]) }
        }
        func addGuestPlace(id: String) async throws -> GuestShare {
            try await request {
                zones[id]?.share?.participants.append(Self.person("place-\(id)", accepted: false))
                zones[id]?.share?.links["place-\(id)"] = URL(string: "https://example.com/\(id)")
                return zones[id]?.share ?? GuestShare(participants: [])
            }
        }
        func share(id: String) async throws -> GuestShare? { try await request { zones[id]?.share } }
        func deleteZone(id: String) async throws { try await request { zones[id] = nil } }

        var chapters: [String: Set<String>] = [:]
        var joined: [String: GuestZoneIndex.Host] = [:]
        func ownZones() async throws -> Set<String> { try await request { Set(zones.keys) } }
        func tripIDs(id: String) async throws -> Set<String> { try await request { chapters[id] ?? [] } }
        func joinedZones() async throws -> [String: GuestZoneIndex.Host] { try await request { joined } }
        func isGone(id: String, host: GuestZoneIndex.Host) async throws -> Bool { try await request { joined[id] == nil } }
        func leaveZone(id: String, host: GuestZoneIndex.Host) async throws { try await request { joined[id] = nil } }

        func open(_ id: String, as account: String) {
            zones[id]?.share?.participants[1] = Self.person("place-\(id)", accepted: true)
            zones[id]?.share?.joinedAccountIDs = [account]
        }

        static func person(_ id: String, isOwner: Bool = false, accepted: Bool) -> InvitationLinkPlan.Participant {
            .init(id: id, isOwner: isOwner, hasAccepted: accepted, isWaiting: !accepted, hasOneTimeLink: !isOwner)
        }
    }

    final class Ledgers: GuestLedgerStore {
        var rows: [String: GuestLedger?] = [:]
        var failsToSave = false
        func all() throws -> [String: GuestLedger?] { rows }
        func save(_ ledger: GuestLedger, id: String) throws {
            if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
            if case .some(.some(let known)) = rows[id] { rows[id] = .merge(known, ledger) } else { rows[id] = ledger }
        }
        var open: [String] { rows.filter { $0.value?.closedAt == nil }.map(\.key) }
    }

    private let cloud = Cloud()
    private let ledgers = Ledgers()
    private var folder: URL!
    private var accountID = "_owner"
    private var registered: [String] = []
    private var changed: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_770_000_000)

    override func setUp() async throws { folder = SyncFixtures.temporaryFolder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A new one is what a restart leaves: only the disk and iCloud.
    private func launch() -> GuestInvitations {
        GuestInvitations(account: { [unowned self] in
            GuestInvitations.Account(
                accountID: accountID, folder: folder.appendingPathComponent(accountID), cloud: cloud, ledgers: ledgers,
                register: { self.registered.append($0) }, ledgerChanged: { self.changed.append($0) })
        }, now: { [unowned self] in
            clock += 1
            return clock
        })
    }

    private func begun() throws -> Set<String> {
        try GuestZoneIndex.load(accountFolder: folder.appendingPathComponent("_owner")).begun
    }

    private func expect(_ expected: PeopleSharingProblem, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Must throw \(expected)", line: line)
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, expected, line: line) }
    }

    private func id(_ link: SharingLink) throws -> String {
        guard case .guest(let id) = link.person else { throw PeopleSharingProblem.refused }
        return id
    }

    func testALinkIsThereOnceICloudSavedThePlace() async throws {
        let sharing = launch()
        let link = try await sharing.makeLink(tripIDs: ["kyoto"])
        let id = try id(link)
        XCTAssertEqual(link.url, cloud.zones[id]?.share?.links["place-\(id)"])
        XCTAssertEqual(registered, [id])
        XCTAssertEqual(try begun(), [])
        XCTAssertEqual(try sharing.people(), [SharedPerson(id: .guest(id), state: .waiting, tripIDs: ["kyoto"])])

        let again = try await sharing.linkAgain(id: id)
        XCTAssertEqual(again, link)
        XCTAssertEqual(cloud.zones[id]?.share?.participants.count, 2, "Never a second place in one zone")
    }

    func testARequestThatFailsLeavesNothing() async throws {
        for lost in [false, true] {
            for request in 1...3 {
                cloud.requests = 0
                cloud.failsFrom = request
                cloud.answersLost = lost
                let sharing = launch()
                await expect(.offline) { _ = try await sharing.makeLink(tripIDs: ["kyoto"]) }
                XCTAssertEqual(ledgers.open, [], "request \(request)")
                XCTAssertEqual(try sharing.people(), [])

                // Back online, what iCloud may have is cleared away.
                cloud.failsFrom = nil
                await sharing.finishBegun()
                XCTAssertTrue(cloud.zones.isEmpty, "request \(request)")
                XCTAssertEqual(try begun(), [])
                XCTAssertEqual(registered, [])

                let link = try await sharing.makeLink(tripIDs: ["kyoto"])
                XCTAssertEqual(try sharing.people().map(\.id), [link.person])
                try cleanUp(id(link))
            }
        }
    }

    private func cleanUp(_ id: String) {
        cloud.zones[id] = nil
        ledgers.rows[id] = nil
        registered = []
    }

    func testOfflineThereIsNoLedgerAtAll() async throws {
        cloud.failsFrom = 1
        let sharing = launch()
        await expect(.offline) { _ = try await sharing.makeLink(tripIDs: ["kyoto"]) }
        XCTAssertTrue(ledgers.rows.isEmpty)
    }

    /// The app is ended while each request runs: the rest never happens.
    func testARestartAtAnyPointFindsWhatIsLeft() async throws {
        for request in 1...3 {
            for done in [false, true] {
                cloud.requests = 0
                let stopped = expectation(description: "stopped at \(request)")
                let running = launch()
                cloud.during = { [cloud] number in
                    guard number == request else { return }
                    if done, let id = cloud.zones.keys.first ?? self.ledgers.rows.keys.first {
                        if request == 2 { cloud.zones[id]?.share = GuestShare(participants: [Cloud.person("owner", isOwner: true, accepted: true)]) }
                        if request == 3 {
                            cloud.zones[id]?.share?.participants.append(Cloud.person("place-\(id)", accepted: false))
                            cloud.zones[id]?.share?.links["place-\(id)"] = URL(string: "https://example.com/\(id)")
                        }
                    }
                    stopped.fulfill()
                    try? await Task.sleep(for: .seconds(3600))
                }
                let work = Task { try? await running.makeLink(tripIDs: ["kyoto"]) }
                await fulfillment(of: [stopped], timeout: 5)
                cloud.during = nil

                let next = launch()
                XCTAssertEqual(try next.people(), [], "Half made, it is nobody")
                await next.finishBegun()
                XCTAssertEqual(try begun(), [])
                if request == 3, done {
                    let person = try XCTUnwrap(next.people().first, "Its link may have gone out")
                    guard case .guest(let id) = person.id else { return XCTFail("a guest") }
                    XCTAssertEqual(registered, [id])
                    _ = try await next.linkAgain(id: id)
                    cleanUp(id)
                } else {
                    XCTAssertTrue(cloud.zones.isEmpty)
                    XCTAssertEqual(ledgers.open, [])
                    XCTAssertEqual(registered, [])
                }
                work.cancel()
            }
        }
    }

    func testTwoPeopleAtOnceGetAZoneEachWithTheirOwnChapters() async throws {
        let sharing = launch()
        cloud.during = { _ in await Task.yield() }
        async let first = sharing.makeLink(tripIDs: ["kyoto"])
        async let second = sharing.makeLink(tripIDs: ["oslo"])
        let links = try await [first, second]
        XCTAssertNotEqual(links[0].person, links[1].person)
        let people = try sharing.people()
        XCTAssertEqual(people.first { $0.id == links[0].person }?.tripIDs, ["kyoto"])
        XCTAssertEqual(people.first { $0.id == links[1].person }?.tripIDs, ["oslo"])
        for zone in cloud.zones.values { XCTAssertEqual(zone.share?.participants.count, 2) }
    }

    func testAUsedLinkIsNeverHandedOutAgain() async throws {
        let sharing = launch()
        let id = try await id(sharing.makeLink(tripIDs: ["kyoto"]))
        cloud.open(id, as: "_guest")
        await expect(.changed) { _ = try await sharing.linkAgain(id: id) }
        // After they left, iCloud reports the place as waiting again.
        var ledger = try XCTUnwrap(ledgers.rows[id] ?? nil)
        ledger.join(accountID: "_guest", at: clock)
        try ledgers.save(ledger, id: id)
        cloud.zones[id]?.share?.participants[1] = Cloud.person("place-\(id)", accepted: false)
        cloud.zones[id]?.share?.joinedAccountIDs = []
        await expect(.changed) { _ = try await sharing.linkAgain(id: id) }
        cloud.zones[id] = nil
        await expect(.changed) { _ = try await sharing.linkAgain(id: id) }
    }

    func testChaptersChangeForOnePersonAndOffline() async throws {
        let sharing = launch()
        let one = try await id(sharing.makeLink(tripIDs: ["kyoto"]))
        let other = try await id(sharing.makeLink(tripIDs: ["kyoto"]))
        cloud.failsFrom = 0
        changed = []
        try sharing.setTrip("oslo", shared: true, id: one)
        try sharing.setTrip("kyoto", shared: false, id: one)
        try sharing.setTrip("kyoto", shared: false, id: one)
        XCTAssertEqual(changed, [one, one], "Only what changed is worked out again")
        XCTAssertEqual((ledgers.rows[one] ?? nil)?.sharedTripIDs, ["oslo"])
        XCTAssertEqual((ledgers.rows[other] ?? nil)?.sharedTripIDs, ["kyoto"])

        var ledger = try XCTUnwrap(ledgers.rows[one] ?? nil)
        ledger.close(at: clock)
        try ledgers.save(ledger, id: one)
        XCTAssertThrowsError(try sharing.setTrip("kyoto", shared: true, id: one)) {
            XCTAssertEqual($0 as? PeopleSharingProblem, .changed)
        }
    }

    func testAnotherAccountMeanwhileIsNeverTouched() async throws {
        for request in 1...3 {
            cloud.requests = 0
            accountID = "_owner"
            let sharing = launch()
            cloud.during = { [unowned self] in if $0 == request { accountID = "_someone" } }
            await expect(.changed) { _ = try await sharing.makeLink(tripIDs: ["kyoto"]) }
            XCTAssertEqual(cloud.requests, request, "Nothing more is asked")
            XCTAssertEqual(registered, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("_someone").path))

            accountID = "_owner"
            cloud.during = nil
            await sharing.finishBegun()
            if request < 3 { XCTAssertTrue(cloud.zones.isEmpty) }
            cloud.zones = [:]
            ledgers.rows = [:]
            registered = []
        }
    }

    func testAFullDiskLeavesNothingInICloud() async throws {
        ledgers.failsToSave = true
        let sharing = launch()
        await expect(.notReady) { _ = try await sharing.makeLink(tripIDs: ["kyoto"]) }
        XCTAssertTrue(cloud.zones.isEmpty)
        XCTAssertEqual(try begun(), [])
        // Full only once the ledger is there: the zone goes all the same.
        ledgers.failsToSave = false
        cloud.during = { [unowned self] in if $0 % 2 == 1 { ledgers.failsToSave = !ledgers.rows.isEmpty } }
        cloud.requests = 0
        cloud.failsFrom = 3
        cloud.problem = .refused
        let again = launch()
        await expect(.refused) { _ = try await again.makeLink(tripIDs: ["kyoto"]) }
        XCTAssertEqual(try begun().count, 1, "Its ledger is still open, so it stays noted")
        cloud.during = nil
        cloud.failsFrom = nil
        ledgers.failsToSave = false
        await again.finishBegun()
        XCTAssertTrue(cloud.zones.isEmpty)
        XCTAssertEqual(ledgers.open, [])
    }

    func testWhatCannotBeReadIsNotTakenForNothing() async throws {
        ledgers.rows["unreadable"] = .some(nil)
        let sharing = launch()
        XCTAssertEqual(try sharing.people(), [SharedPerson(id: .guest("unreadable"), state: .joined, knowsTrips: false)])
        XCTAssertTrue(sharing.isReadable, "Everyone is listed, though not everything is known")

        let account = folder.appendingPathComponent("_owner")
        let index = GuestZoneIndex.fileURL(accountFolder: account)
        try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: index)
        XCTAssertEqual(try launch().people().count, 1, "Nobody with access is hidden")
        _ = try await sharing.makeLink(tripIDs: ["kyoto"])
        XCTAssertEqual(try sharing.people().count, 2)
        let kept = try FileManager.default.contentsOfDirectory(atPath: index.deletingLastPathComponent().path)
            .filter { $0.hasPrefix("index-damaged-") }
        XCTAssertEqual(kept.count, 1)
    }

    /// The note of a half-made zone is lost: it shows as waiting until its link is asked for.
    func testAHalfMadeZoneNobodyNotedIsClearedWhenAskedFor() async throws {
        for hasShare in [false, true] {
            let sharing = launch(), id = GuestZone.newID()
            ledgers.rows[id] = GuestLedger()
            if hasShare { cloud.zones[id] = .init(share: GuestShare(participants: [Cloud.person("owner", isOwner: true, accepted: true)])) }
            XCTAssertEqual(try sharing.people().map(\.id), [.guest(id)])
            await expect(.changed) { _ = try await sharing.linkAgain(id: id) }
            XCTAssertEqual(try sharing.people(), [])
            XCTAssertTrue(cloud.zones.isEmpty)
            XCTAssertEqual(try begun(), [])
        }
    }

    /// Asked for on another device while the first one is still making the zone:
    /// that device is about to show its link, so the zone must stay.
    func testAnotherDeviceLeavesAZoneAloneThatIsStillBeingMade() async throws {
        for request in 2...3 {
            cloud.requests = 0
            var answers: [PeopleSharingProblem?] = []
            cloud.during = { [unowned self] number in
                guard number == request, let id = ledgers.rows.keys.first else { return }
                cloud.during = nil
                // The other device: the same ledgers and iCloud, a disk of its own.
                let other = GuestInvitations(account: { [unowned self] in
                    GuestInvitations.Account(
                        accountID: "_owner", folder: folder.appendingPathComponent("other"), cloud: cloud, ledgers: ledgers,
                        register: { _ in }, ledgerChanged: { _ in })
                }, now: { [unowned self] in clock })
                do {
                    _ = try await other.linkAgain(id: id)
                    answers.append(nil)
                } catch { answers.append(error as? PeopleSharingProblem) }
            }
            let link = try await launch().makeLink(tripIDs: ["kyoto"])
            XCTAssertEqual(answers, [.notReady])
            let id = try id(link)
            XCTAssertNotNil(cloud.zones[id]?.share?.links["place-\(id)"], "The link shown leads somewhere")
            XCTAssertEqual(ledgers.open, [id])
            cleanUp(id)
            cloud.zones = [:]
        }
    }

    func testARestoredBackupKeepsTheNoteOfAHalfMadeZone() async throws {
        cloud.failsFrom = 3
        await expect(.offline) { _ = try await self.launch().makeLink(tripIDs: ["kyoto"]) }
        // The backup is from when the ledger was still open.
        let id = try XCTUnwrap(ledgers.rows.keys.first)
        ledgers.rows[id] = GuestLedger()
        let account = folder.appendingPathComponent("account-one")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("_owner"), to: account)
        try SyncStateStore.forgetProgressAfterRestore(root: folder, restoredAt: clock)
        try FileManager.default.moveItem(at: account, to: folder.appendingPathComponent("_owner"))

        cloud.failsFrom = nil
        let sharing = launch()
        XCTAssertEqual(try sharing.people(), [])
        await sharing.finishBegun()
        XCTAssertTrue(cloud.zones.isEmpty)
        XCTAssertEqual(ledgers.open, [])
    }

    func testAnotherAccountsPeopleAreNotListed() async throws {
        let sharing = launch()
        let id = try await id(sharing.makeLink(tripIDs: ["kyoto"]))
        accountID = "_someone"
        XCTAssertEqual(try sharing.people(), [])
        XCTAssertThrowsError(try sharing.setTrip("oslo", shared: true, id: id))
    }

    func testAZoneAnotherDeviceClosedMeanwhileGivesNoLink() async throws {
        let sharing = launch()
        cloud.during = { [unowned self] number in
            guard number == 3, let id = ledgers.rows.keys.first, var ledger = ledgers.rows[id] ?? nil else { return }
            ledger.close(at: clock)
            try? ledgers.save(ledger, id: id)
        }
        await expect(.changed) { _ = try await sharing.makeLink(tripIDs: ["kyoto"]) }
        XCTAssertTrue(cloud.zones.isEmpty)
        XCTAssertEqual(registered, [])
    }
}
