import Foundation
import XCTest
@testable import MomentsCore

/// Leaving somebody's zone, against the fake iCloud of `GuestInvitationsTests`:
/// it can stop answering, and the account or another step can change meanwhile.
@MainActor
final class GuestHostLeaveTests: XCTestCase {
    private let cloud = GuestInvitationsTests.Cloud()
    private let ledgers = GuestInvitationsTests.Ledgers()
    private let id = GuestZone.newID(), other = GuestZone.newID()
    private let host = GuestZoneIndex.Host(zoneOwnerName: "_host", accountID: "_host", since: Date(timeIntervalSince1970: 1))
    private var folder: URL!
    private var accountID = "_guest"
    /// What the engine was told.
    private var steps: [String] = []
    private var whileStopping: (() -> Void)?
    private var clock = Date(timeIntervalSince1970: 1_770_000_000)

    override func setUp() async throws {
        folder = SyncFixtures.temporaryFolder()
        cloud.joined = [id: host, other: host]
        var index = GuestZoneIndex()
        index.hosts = cloud.joined
        index.hosts[id]?.tripIDs = ["theirs"]
        try index.save(accountFolder: account)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private var account: URL { folder.appendingPathComponent("_guest") }

    /// A new one is what a restart leaves: only the disk and iCloud.
    private func launch() -> GuestInvitations {
        GuestInvitations(account: { [unowned self] in
            var account = GuestInvitations.Account(
                accountID: accountID, folder: folder.appendingPathComponent(accountID), cloud: cloud, ledgers: ledgers,
                register: { _ in XCTFail("Not a zone of one's own") }, ledgerChanged: { _ in })
            account.stopSyncingHost = { id, host in
                XCTAssertEqual(host.zoneOwnerName, "_host")
                self.steps.append("stop \(id)")
                self.whileStopping?()
            }
            account.syncHost = { self.steps.append("sync \($0)") }
            return account
        }, now: { [unowned self] in
            clock += 1
            return clock
        })
    }

    private func left(_ id: String) throws -> Bool { try GuestZoneIndex.load(accountFolder: account).hosts[id]?.endedAt != nil }

    private func expect(_ expected: PeopleSharingProblem, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Must throw \(expected)", line: line)
        } catch { XCTAssertEqual(error as? PeopleSharingProblem, expected, line: line) }
    }

    func testLeavingOneShareLeavesTheOthers() async throws {
        let sharing = launch()
        cloud.during = { _ in XCTAssertEqual(self.steps, ["stop \(self.id)"], "Nothing is sent while it goes") }
        try await sharing.leave(id: id)
        XCTAssertEqual(steps, ["stop \(id)"])
        XCTAssertEqual(Set(cloud.joined.keys), [other])
        XCTAssertTrue(try left(id))
        XCTAssertFalse(try left(other))
        XCTAssertEqual(try sharing.people().map(\.id), [.host(other)])
        let index = try GuestZoneIndex.load(accountFolder: account)
        XCTAssertEqual(index.hosts[id]?.tripIDs, ["theirs"], "Whose chapters they were stays known")
        XCTAssertEqual(index.everyHost, ["_host"])
        XCTAssertNil(index.hosts[id]?.clearedAt, "What it brought goes with the next engines")

        cloud.requests = 0
        await expect(.changed) { try await sharing.leave(id: self.id) }
        await expect(.changed) { try await sharing.leave(id: "nobody") }
        XCTAssertEqual(cloud.requests, 0)
    }

    func testPressedTwiceItIsLeftOnce() async throws {
        let sharing = launch()
        var second: Task<Void, any Error>?
        cloud.during = { number in
            guard number == 1 else { return }
            second = Task { try await sharing.leave(id: self.id) }
            await Task.yield()
        }
        try await sharing.leave(id: id)
        await expect(.changed) { try await second?.value }
        XCTAssertEqual(cloud.requests, 1)
    }

    func testOfflineOrRefusedItSyncsOn() async throws {
        for problem in [PeopleSharingProblem.offline, .refused] {
            steps = []
            cloud.failsFrom = 0
            cloud.problem = problem
            await expect(problem) { try await self.launch().leave(id: self.id) }
            XCTAssertEqual(steps, ["stop \(id)", "sync \(id)"])
            XCTAssertFalse(try left(id))
            XCTAssertNotNil(cloud.joined[id])
        }
        cloud.failsFrom = nil
        try await launch().leave(id: id)
        XCTAssertTrue(try left(id))
    }

    /// iCloud did it and the answer never came: the engine finds the zone
    /// gone, at once or after a restart, and leaving again works too.
    func testALostAnswer() async throws {
        for leavesAgain in [false, true] {
            cloud.failsFrom = 0
            cloud.answersLost = true
            let zone = leavesAgain ? other : id
            await expect(.offline) { try await self.launch().leave(id: zone) }
            XCTAssertNil(cloud.joined[zone])
            XCTAssertFalse(try left(zone))
            XCTAssertEqual(steps.last, "sync \(zone)")
            cloud.failsFrom = nil
            if leavesAgain { try await launch().leave(id: zone) } else {
                let ended = await launch().hostEnded(id: zone)
                XCTAssertEqual(ended, true)
            }
            XCTAssertTrue(try left(zone))
        }
    }

    /// They are out, so this is no failure; the engine tells it once more.
    func testLeftButNotKeptOnThisDevice() async throws {
        let sharing = launch(), file = GuestZoneIndex.fileURL(accountFolder: account), aside = folder.appendingPathComponent("aside")
        cloud.during = { _ in
            // A folder in its place can be neither read nor written over.
            try? FileManager.default.moveItem(at: file, to: aside)
            try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        }
        try await sharing.leave(id: id)
        cloud.during = nil
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: aside, to: file)
        XCTAssertEqual(steps, ["stop \(id)", "sync \(id)"])
        XCTAssertFalse(try left(id))
        let ended = await launch().hostEnded(id: id)
        XCTAssertEqual(ended, true)
        XCTAssertTrue(try left(id))
    }

    func testWhatWaitsGoesFirst() async throws {
        let sharing = launch()
        cloud.requests = 0
        await expect(.unsent(2)) { try await sharing.leave(id: self.id) { 2 } }
        await expect(.notReady) { try await sharing.leave(id: self.id) { nil } }
        cloud.failsFrom = 0
        await expect(.offline) { try await sharing.leave(id: self.id) { 2 } }
        XCTAssertEqual(steps, [], "It never stopped")
        XCTAssertFalse(try left(id))

        cloud.failsFrom = nil
        try await sharing.leave(id: id) {
            XCTAssertEqual(self.steps, [], "It still syncs")
            return 0
        }
        XCTAssertTrue(try left(id))
        // Its owner ended the other one: nothing can go there any more.
        cloud.joined = [:]
        await expect(.changed) { try await sharing.leave(id: self.other) { 1 } }
    }

    func testAnotherAccountDuringAnyWait() async throws {
        for wait in ["send", "gone", "stop", "leave"] {
            accountID = "_guest"
            cloud.joined[id] = host
            steps = []
            whileStopping = wait == "stop" ? { self.accountID = "_someone" } : nil
            cloud.during = wait == "gone" || wait == "leave" ? { _ in self.accountID = "_someone" } : nil
            await expect(.changed) {
                try await self.launch().leave(id: self.id) {
                    if wait == "send" { self.accountID = "_someone" }
                    return wait == "gone" ? 1 : 0
                }
            }
            XCTAssertFalse(steps.contains("sync \(id)"), "Not in the other account's engine")
            XCTAssertFalse(try left(id), wait)
            XCTAssertEqual(cloud.joined[id] == nil, wait == "leave")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("_someone").path))
        }
        // Back in the first account, its engine finds the zone gone.
        accountID = "_guest"
        cloud.during = nil
        let ended = await launch().hostEnded(id: id)
        XCTAssertEqual(ended, true)
    }

    /// iCloud listed the zones just before this person left one.
    func testAnOlderListDoesNotBringItBack() async throws {
        let sharing = launch()
        for endsByItself in [false, true] {
            let zone = endsByItself ? other : id
            let listed = cloud.joined
            cloud.requests = 0
            cloud.during = { number in
                guard number == 1 else { return }
                if endsByItself {
                    self.cloud.joined[zone] = nil
                    let ended = await sharing.hostEnded(id: zone)
                    XCTAssertEqual(ended, true)
                } else { try? await sharing.leave(id: zone) }
                self.cloud.joined = listed
            }
            try await sharing.findZones(ownZoneWasRead: false)
            XCTAssertTrue(try left(zone))
            cloud.during = nil
            cloud.joined[zone] = nil
        }
        // Asked after that, iCloud is believed.
        cloud.joined[id] = host
        try await sharing.findZones(ownZoneWasRead: false)
        XCTAssertFalse(try left(id))
    }

    /// The list is asked for while leaving waits for iCloud, and comes after.
    func testAListAskedForWhileLeavingDoesNotBringItBack() async throws {
        let sharing = launch(), listed = cloud.joined
        var finding: Task<Void, any Error>?
        var isLeft = false
        cloud.during = { number in
            if number == 1 {
                finding = Task { try await sharing.findZones(ownZoneWasRead: false) }
                while self.cloud.requests < 2 { await Task.yield() }
            } else {
                while !isLeft { await Task.yield() }
                self.cloud.joined = listed
            }
        }
        try await sharing.leave(id: id)
        isLeft = true
        try await finding?.value
        XCTAssertTrue(try left(id))
    }
}
