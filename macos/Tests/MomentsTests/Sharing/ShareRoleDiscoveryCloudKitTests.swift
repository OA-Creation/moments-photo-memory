import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Checks `SharingController`'s CloudKit-to-`ShareRoleDiscovery` observation
/// helpers and `SharingLabRemote`'s `resetLocalShareSettings` validation using
/// in-memory CloudKit records and temporary stores. No CloudKit requests are
/// made.
final class ShareRoleDiscoveryCloudKitTests: XCTestCase {
    private var container: ModelContainer?
    private var folder: URL?

    override func tearDown() {
        container = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        super.tearDown()
    }

    func testPrivateZoneObservationMapsNilAndRealCKShare() {
        let missing = SharingController.privateZoneObservation(
            zoneName: SharingController.zoneName,
            share: nil,
            tripIDs: ["trip-1"]
        )
        XCTAssertEqual(missing.zoneName, SharingController.zoneName)
        XCTAssertFalse(missing.hasShare)
        XCTAssertEqual(missing.tripIDs, ["trip-1"])
        XCTAssertEqual(
            ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-owner",
                privateZones: [missing]
            )),
            .none
        )

        let zoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let share = CKShare(recordZoneID: zoneID)
        let observed = SharingController.privateZoneObservation(
            zoneName: SharingController.zoneName,
            share: share,
            tripIDs: ["trip-1", "trip-2"]
        )
        XCTAssertEqual(observed.zoneName, SharingController.zoneName)
        XCTAssertTrue(observed.hasShare)
        XCTAssertEqual(observed.tripIDs, ["trip-1", "trip-2"])
        XCTAssertEqual(
            ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-owner",
                privateZones: [observed]
            )),
            .owner(
                partnerAccountID: nil,
                partnerJoined: false,
                sharingSince: share.creationDate,
                sharedTripIDs: ["trip-1", "trip-2"]
            )
        )
    }

    func testSharedZoneObservationMapsCKRecordZoneAndSharePresence() {
        let zoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: "acct-owner")
        let zone = CKRecordZone(zoneID: zoneID)
        let share = CKShare(recordZoneID: zoneID)

        let live = SharingController.sharedZoneObservation(zone: zone, share: share)
        XCTAssertEqual(live.zoneName, SharingController.zoneName)
        XCTAssertEqual(live.ownerName, "acct-owner")
        XCTAssertTrue(live.hasShare)
        XCTAssertEqual(
            ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-partner",
                sharedZones: [live]
            )),
            .participant(zoneOwnerName: "acct-owner", partnerAccountID: "acct-owner")
        )

        let dead = SharingController.sharedZoneObservation(zone: zone, share: nil)
        XCTAssertFalse(dead.hasShare)
        XCTAssertEqual(
            ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-partner",
                sharedZones: [dead]
            )),
            .none
        )
    }

    func testTripIDExtractsExplicitFieldAndPlainRecordName() {
        let zoneID = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)

        let hashedName = SyncRecordName.make(type: .trip, id: "trip with spaces / 旅程")
        let hashedRecord = CKRecord(
            recordType: SyncRecordType.trip.rawValue,
            recordID: CKRecord.ID(recordName: hashedName, zoneID: zoneID)
        )
        hashedRecord[SyncSchema.idField] = "trip with spaces / 旅程" as NSString
        XCTAssertEqual(SharingController.tripID(from: hashedRecord), "trip with spaces / 旅程")

        let plainName = SyncRecordName.make(type: .trip, id: "lab-trip-1")
        let plainRecord = CKRecord(
            recordType: SyncRecordType.trip.rawValue,
            recordID: CKRecord.ID(recordName: plainName, zoneID: zoneID)
        )
        XCTAssertEqual(SharingController.tripID(from: plainRecord), "lab-trip-1")

        plainRecord[SyncSchema.idField] = "   " as NSString
        XCTAssertEqual(SharingController.tripID(from: plainRecord), "lab-trip-1")

        let unparseable = CKRecord(
            recordType: SyncRecordType.trip.rawValue,
            recordID: CKRecord.ID(recordName: "h-Trip-orphan", zoneID: zoneID)
        )
        XCTAssertNil(SharingController.tripID(from: unparseable))
    }

    @MainActor
    func testResetLocalShareSettingsCommandValidatesEnvironmentAndArguments() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let folder: URL = FileManager.default.temporaryDirectory
            .appending(path: "lab-reset-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder

        for environment in ["none", "production"] {
            let remote = SharingLabRemote(
                mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox-\(environment)")),
                sharing: SharingController(),
                container: container,
                originals: folder.appending(path: "originals"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
                environment: { environment }
            )
            do {
                _ = try await remote.perform(SharingLabCommand(id: "1", op: "resetLocalShareSettings", args: [:]))
                XCTFail("resetLocalShareSettings should be refused in \(environment)")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(why.contains(environment), why)
            }
        }

        let devRemote = SharingLabRemote(
            mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox-dev")),
            sharing: SharingController(),
            container: container,
            originals: folder.appending(path: "originals"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            environment: { "development" }
        )
        do {
            _ = try await devRemote.perform(SharingLabCommand(
                id: "2",
                op: "resetLocalShareSettings",
                args: ["removeReceived": "maybe"]
            ))
            XCTFail("invalid removeReceived should be refused")
        } catch let error as SharingLabError {
            guard case .refused(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("true or false"), why)
        }
    }
}
