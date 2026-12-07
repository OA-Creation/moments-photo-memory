import CloudKit
import MomentsCore
import XCTest
@testable import Moments

/// The pieces of Sync now's direct read of the zone that need no iCloud
/// (`ZoneDirectRead.swift`). The read itself runs in the sharing lab
/// (docs/sharing-lab.md): without a push, Sync now must bring the other
/// person's change.
final class ZoneDirectReadTests: XCTestCase {
    func testTheGateLetsOneReadThroughEveryFewSeconds() {
        var gate = ZoneDirectReadGate(minimumGap: 15)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(gate.take(now: start))
        // The sharing lab asks every 3 seconds.
        XCTAssertFalse(gate.take(now: start.addingTimeInterval(3)))
        XCTAssertFalse(gate.take(now: start.addingTimeInterval(14)))
        XCTAssertTrue(gate.take(now: start.addingTimeInterval(15)))
    }

    func testTheGateWaitsAsLongAsCloudKitAsks() {
        var gate = ZoneDirectReadGate(minimumGap: 15)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(gate.take(now: start))
        gate.wait(60, now: start)
        XCTAssertFalse(gate.take(now: start.addingTimeInterval(59)))
        XCTAssertTrue(gate.take(now: start.addingTimeInterval(60)))
        // A shorter wait than the gap still keeps the gap.
        gate.wait(2, now: start.addingTimeInterval(80))
        XCTAssertFalse(gate.take(now: start.addingTimeInterval(90)))
    }

    func testFailuresSayWhatToDo() {
        XCTAssertEqual(ZoneDirectRead.failure(of: CKError(.zoneNotFound)), .zoneGone)
        XCTAssertEqual(ZoneDirectRead.failure(of: CKError(.userDeletedZone)), .zoneGone)
        XCTAssertEqual(ZoneDirectRead.failure(of: CKError(.changeTokenExpired)), .tokenExpired)
        let limited = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 3.0])
        XCTAssertEqual(ZoneDirectRead.failure(of: limited), .wait(seconds: 3))
        XCTAssertEqual(ZoneDirectRead.failure(of: CKError(.networkUnavailable)), .wait(seconds: 0))
        XCTAssertEqual(ZoneDirectRead.failure(of: CKError(.permissionFailure)), .other)
        struct NotCloudKit: Error {}
        XCTAssertEqual(ZoneDirectRead.failure(of: NotCloudKit()), .other)
    }

    func testAZoneErrorInsideAPartialFailureCounts() {
        let zone = CKRecordZone.ID(zoneName: "Moments", ownerName: "_owner")
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [zone: CKError(.zoneNotFound)]])
        XCTAssertEqual(ZoneDirectRead.failure(of: partial), .zoneGone)
    }

    func testNoTokenOrAnUnreadableOneMeansStartingAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "zone-direct-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = ZoneChangeTokenFile(stateFolder: folder, scope: SyncDatabaseScope.sharedDatabase.rawValue)
        XCTAssertNil(file.load())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a token".utf8).write(to: file.url)
        XCTAssertNil(file.load())
        file.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// An expired token may mean the zone was deleted and made again: the
    /// next list must not read what the new zone lacks as deleted.
    func testAnExpiredTokenIsRemembered() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "zone-direct-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = ZoneChangeTokenFile(stateFolder: folder, scope: SyncDatabaseScope.sharedDatabase.rawValue)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("token".utf8).write(to: file.url)
        XCTAssertFalse(file.expired)
        file.noteExpired()
        XCTAssertTrue(file.expired)
        XCTAssertNil(file.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// Signing out, a share that ended and a restored backup forget the
    /// engine's state folder; the direct read's token has to go with it, or
    /// the next share would read from the old one's place.
    func testForgettingSyncStateForgetsTheToken() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "zone-direct-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = try SyncStateStore(folder: folder)
        let file = ZoneChangeTokenFile(stateFolder: folder, scope: SyncDatabaseScope.privateDatabase.rawValue)
        try Data("token".utf8).write(to: file.url)
        try state.reset()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }
}
