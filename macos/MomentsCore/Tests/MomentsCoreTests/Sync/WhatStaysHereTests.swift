import Foundation
@testable import MomentsCore
import XCTest

/// What belongs in the scope of a zone but is not to go there
/// (`SyncCoordinator.staysHere`).
final class WhatStaysHereTests: XCTestCase {
    private typealias F = SyncFixtures
    private let wish = SyncRecordKey(.wishlistPlace, "wish")

    private func record() -> SyncRecord {
        SyncRecord(type: .wishlistPlace, id: "wish", fields: [
            "displayName": .string("Somewhere"), "createdAt": .date(F.at(1)), "updatedAt": .date(F.at(1)),
            "proposedByAccountID": .string(F.ownerAccount)
        ])
    }

    private func mac(_ zone: InMemorySyncServer) throws -> (coordinator: SyncCoordinator, driver: InMemorySyncDriver) {
        let folder: URL = F.temporaryFolder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let coordinator = SyncCoordinator(
            accounts: SyncAccountMap(currentAccountID: F.ownerAccount, partnerAccountID: F.partnerAccount),
            state: try SyncStateStore(folder: folder), database: .privateDatabase, local: InMemorySyncLocalStore([record()])
        )
        coordinator.coupleRitualsEnabled = { true }
        return (coordinator, InMemorySyncDriver(coordinator: coordinator, server: zone))
    }

    func testItIsInTheScopeButNeverQueuedUntilItMayGo() throws {
        for snapshot in [true, false] { try check(snapshot: snapshot) }
    }

    /// `snapshot`: the reconcile of the owner's app, which has the whole
    /// library at hand.
    private func check(snapshot: Bool) throws {
        let zone = InMemorySyncServer()
        let (coordinator, driver) = try mac(zone)
        var stays = true
        coordinator.staysHere = { _ in stays }
        func look() {
            if snapshot { return coordinator.reconcileSharedSnapshot([record()], keys: [wish], memoryChanges: nil) }
            coordinator.updateSharedKeys([wish], wholeLibrary: true)
            coordinator.reconcile(localRecords: [record()])
        }
        for _ in 0..<2 { look() }
        XCTAssertTrue(coordinator.pending.keys(for: .save).isEmpty)
        XCTAssertFalse(coordinator.hasChangesToSend())

        stays = false
        look()
        XCTAssertEqual(Set(coordinator.pending.keys(for: .save)), [wish])

        // Learned after it was queued.
        stays = true
        driver.send()
        XCTAssertFalse(coordinator.hasChangesToSend())
        XCTAssertTrue(zone.records(of: .wishlistPlace).isEmpty)

        stays = false
        look()
        driver.send()
        XCTAssertEqual(zone.records(of: .wishlistPlace).count, 1)
    }
}
