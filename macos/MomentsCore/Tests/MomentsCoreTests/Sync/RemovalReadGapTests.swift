import Foundation
import XCTest
@testable import MomentsCore

/// Known gap: two removals that are still sent without looking at the zone's
/// copy first, unlike the owner's Mac (``RemovalReadTests``). A change made on
/// another device that this one has not merged is lost. These tests assert
/// today's outcome; whoever closes the gap turns `lost` around.
final class RemovalReadGapTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photo = F.media("photo", trip: "chosen")
    private let words = F.memory("words", media: "photo", text: "first")
    private var server = InMemorySyncServer()

    override func setUp() { server = InMemorySyncServer() }

    /// Another device of the same person rewrites the words in the zone.
    private func rewriteElsewhere() throws {
        for case let .saved(row, name, tag) in server.changes(since: 0)?.changes ?? [] where row.type == .memory {
            var row = row
            row["text"] = .string("other device")
            row["updatedAt"] = .date(F.at(100))
            guard case .saved? = server.save(row, recordName: name, systemFields: tag) else { break }
            return
        }
        XCTFail("The server should store the change")
    }

    /// `fetched`: the change reached this device while the removal was still
    /// queued. Otherwise the removal goes out before any fetch.
    private func expectLost(_ driver: InMemorySyncDriver, _ local: InMemorySyncLocalStore, fetched: Bool) throws {
        XCTAssertEqual(driver.coordinator.pending.pending(words.key)?.operation, .delete)
        try rewriteElsewhere()
        if fetched { driver.fetch() }
        driver.send()
        XCTAssertTrue(server.records(of: .memory).isEmpty, "fetched \(fetched)")
        XCTAssertTrue(server.records(of: .mediaItem).isEmpty, "fetched \(fetched)")
        XCTAssertNotNil(local.record(for: photo.key), "the photo stays here")
        let lost = local.record(for: words.key)?.string("text") == "first"
            && !local.records.values.contains { $0.string("text") == "other device" }
        XCTAssertTrue(lost, "closed? fetched \(fetched)")
    }

    func testKnownGapTheOwnersPhoneUnsharesATripChangedElsewhere() throws {
        for fetched in [false, true] {
            setUp()
            let folder = F.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let trip = F.trip("chosen")
            let local = InMemorySyncLocalStore([trip, photo, words])
            var shared: Set<String> = [trip.id]
            let coordinator = SyncCoordinator(
                accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
                state: try SyncStateStore(folder: folder), database: .privateDatabase, local: local)
            let writer = PhoneSyncWriter(coordinator: coordinator, zone: .shared,
                                         libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { shared }))
            let driver = InMemorySyncDriver(coordinator: coordinator, server: server)
            writer.shareTrips(shared, localRecords: [trip, photo, words])
            driver.sync()
            XCTAssertEqual(server.records(of: .memory).count, 1)
            shared = []
            writer.unshareTrips([trip.id], remainingSharedTripIDs: [])
            try expectLost(driver, local, fetched: fetched)
        }
    }

    func testKnownGapThePartnerTakesOutTheirOwnPhotoChangedElsewhere() throws {
        for fetched in [false, true] {
            setUp()
            let trip = F.trip("chosen"), home = F.trip("home")
            let owner = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: server,
                                            database: .privateDatabase, records: [trip])
            owner.coordinator.updateSharedKeys([trip.key])
            owner.driver.send()
            let partner = try SimulatedDevice(account: F.partnerAccount, partner: F.ownerAccount, server: server,
                                              database: .sharedDatabase, records: [home])
            partner.driver.fetch()
            func rescope() {
                let rows = Array(partner.local.records.values)
                partner.coordinator.updateSharedKeys(
                    SharingScopeResolver.includedKeys(scope: .selectedTrips([trip.id]), records: rows))
                partner.coordinator.reconcile(localRecords: rows)
            }
            partner.local.write(photo)
            partner.local.write(words)
            rescope()
            partner.driver.sync()
            XCTAssertEqual(server.records(of: .memory).count, 1)
            var taken = photo
            taken["tripID"] = .reference(home.id)
            taken["updatedAt"] = .date(F.at(50))
            partner.local.write(taken)
            rescope()
            try expectLost(partner.driver, partner.local, fetched: fetched)
        }
    }
}
