import XCTest
@testable import MomentsCore

/// The owner's other Mac stopped a chapter; its ledger still waits. This Mac
/// saves a page of those removals and is closed before the fetch ends.
final class SecondMacMidFetchTests: XCTestCase {
    private typealias F = SyncFixtures

    private func mac(_ library: InMemorySyncLocalStore, _ server: InMemorySyncServer, _ folder: URL, isGuestZone: Bool) throws -> (SyncCoordinator, InMemorySyncDriver, () -> Void) {
        let state = try SyncStateStore(folder: folder)
        let view = GuestZoneView(library: library, side: .owner, currentAccountID: "acct-owner", otherAccountID: "acct-guest")
        view.zoneVersion = { state.base(for: $0) }
        let local: any SyncLocalStore = isGuestZone ? view : library
        let mac = SyncCoordinator(accounts: SyncAccountMap(currentAccountID: "acct-owner", partnerAccountID: "acct-guest"),
                                  state: state, database: .privateDatabase, local: local)
        mac.otherZonesHold = { library.record(for: $0) != nil }
        // The whole pass with the old ledger, which still shares the chapter.
        let reconcile: () -> Void = {
            let all: [SyncRecord] = library.records.values.sorted { $0.key < $1.key }
            let seen: [SyncRecord] = isGuestZone ? view.visible(all) : all
            let keys: Set<SyncRecordKey> = SharingScopeResolver.includedKeys(scope: .selectedTrips(["shared"]), records: seen)
            mac.releaseHolds(outside: keys)
            mac.updateSharedKeys(keys)
            mac.reconcile(localRecords: seen)
        }
        return (mac, InMemorySyncDriver(coordinator: mac, server: server), reconcile)
    }

    func testRemovalsReadBeforeTheAppClosedCount() throws {
        for isGuestZone in [true, false] {
            for settled in [true, false] {
                let folder = F.temporaryFolder(), server = InMemorySyncServer(), library = InMemorySyncLocalStore()
                defer { try? FileManager.default.removeItem(at: folder) }
                for record in [F.trip("shared"), F.media("photo", trip: "shared"), F.memory("words", media: "photo", text: "mine", at: 1)] { library.write(record) }
                let (first, driver, reconcile) = try mac(library, server, folder, isGuestZone: isGuestZone)
                for _ in 0..<2 { driver.fetch(); reconcile(); driver.send(now: F.at(10)) }
                try first.flush()
                XCTAssertEqual(server.records(of: .memory).count, 1)
                for (type, id) in [(SyncRecordType.memory, "words"), (.mediaItem, "photo"), (.trip, "shared")] {
                    let name: String = SyncRecordName.make(type: type, id: id)
                    XCTAssertTrue(server.delete(type, recordName: name))
                    first.fetchedDeletion(type: type, recordName: name)
                }
                // The end of the fetch; without it, the app was closed before.
                if settled { first.settleDroppedAfterFetch { _ in false } }
                try first.flush(force: true)

                let (_, again, reconcileAgain) = try mac(library, server, folder, isGuestZone: isGuestZone)
                for _ in 0..<2 { reconcileAgain(); again.send(now: F.at(20)) }
                let back: [String] = [SyncRecordType.trip, .mediaItem, .memory].flatMap { (type: SyncRecordType) -> [String] in server.records(of: type).map(\.id) }
                XCTAssertEqual(back, [], "guest zone: \(isGuestZone), fetch ended: \(settled)")
            }
        }
    }
}
