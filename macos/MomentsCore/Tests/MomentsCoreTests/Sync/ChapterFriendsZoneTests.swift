// high-risk: sharing: friend chapter identity, discovery and lab wipe isolation
import Foundation
import XCTest
@testable import MomentsCore

final class ChapterFriendsZoneTests: XCTestCase {
    private let uuid = "01234567-89AB-4CDE-8012-3456789ABCDE"
    private var current: String { "moments-friends-v1-" + uuid }
    private var future: String { "moments-friends-v2-" + uuid }

    func testFlagDefaultsOffAndLastValidLaunchArgumentWins() throws {
        let defaults = try XCTUnwrap(temporaryDefaults(UUID().uuidString))
        let key = "-MomentsChapterFriends"
        XCTAssertEqual(ChapterFriendsFlag.defaultsKey, "MomentsChapterFriends")
        XCTAssertFalse(ChapterFriendsFlag.isEnabled(in: defaults))
        ChapterFriendsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(ChapterFriendsFlag.isEnabled(in: defaults))
        XCTAssertFalse(ChapterFriendsFlag.isEnabled(in: defaults, launchArguments: [key, "NO"]))
        XCTAssertTrue(ChapterFriendsFlag.isEnabled(in: defaults, launchArguments: [key, "?", key]))
        ChapterFriendsFlag.setEnabled(false, in: defaults)
        let arguments = ["-MomentsVoiceMemories", "NO", key, "0", key, "YES", key, "?"]
        XCTAssertTrue(ChapterFriendsFlag.isEnabled(in: defaults, launchArguments: arguments))
        defaults.set("on", forKey: ChapterFriendsFlag.defaultsKey)
        XCTAssertTrue(ChapterFriendsFlag.isEnabled(in: defaults))
        ChapterFriendsFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(ChapterFriendsFlag.isEnabled(in: defaults))
    }

    func testFreshZonesAreDistinctPrivateAndRoundTrip() throws {
        let first = try XCTUnwrap(ChapterFriendsZone(zoneOwnerName: "01"))
        let second = try XCTUnwrap(ChapterFriendsZone(zoneOwnerName: "01"))
        XCTAssertNotEqual(first.zoneName, second.zoneName)
        for zone in [first, second] {
            XCTAssertEqual(zone.database, .privateDatabase)
            XCTAssertEqual(zone.zoneOwnerName, "01")
            let suffix = String(zone.zoneName.suffix(36))
            let identifier = try XCTUnwrap(UUID(uuidString: suffix))
            XCTAssertEqual(zone.zoneName, "moments-friends-v1-" + identifier.uuidString)
            XCTAssertEqual(ChapterFriendsZone(zoneName: zone.zoneName, zoneOwnerName: "01", database: .privateDatabase), zone)
        }
    }

    func testIdentityIncludesOwnerAndDatabaseAndNeverGuessesOwner() throws {
        let first = try XCTUnwrap(ChapterFriendsZone(zoneName: current, zoneOwnerName: "01", database: .sharedDatabase))
        let other = try XCTUnwrap(ChapterFriendsZone(zoneName: current, zoneOwnerName: "02", database: .sharedDatabase))
        let owned = try XCTUnwrap(ChapterFriendsZone(zoneName: current, zoneOwnerName: "01", database: .privateDatabase))
        XCTAssertEqual(Set([first, other, owned]).count, 3)
        XCTAssertEqual(first.zoneName, current)
        XCTAssertEqual(first.zoneOwnerName, "01")
        XCTAssertEqual(first.database, .sharedDatabase)
        for missing in ["", " \t\n"] {
            XCTAssertNil(ChapterFriendsZone(zoneOwnerName: missing))
            for database in SyncDatabaseScope.allCases {
                XCTAssertNil(ChapterFriendsZone(zoneName: current, zoneOwnerName: missing, database: database))
            }
        }
    }

    func testOnlyCanonicalNamesRouteAndOtherVersionsCannotOpen() {
        XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: current), .friendChapter(zoneName: current))
        for name in [future, "moments-friends-v12-" + uuid] {
            XCTAssertNil(ChapterFriendsZone(zoneName: name, zoneOwnerName: "01", database: .sharedDatabase))
            XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: name), .unsupportedFriendChapter(zoneName: name))
        }
        let prefix = "moments-friends-v1-"
        for name in [
            "", prefix, prefix + " ", prefix + uuid.lowercased(), current.uppercased(),
            " " + current, current + "\n", current + "0", String(current.dropLast()),
            prefix + current, prefix + "moments-shared", prefix + "moments-circle-01",
            "moments-circle-" + current, "moments-circle-" + future,
            "moments-friends-v01-" + uuid, "moments-friends-v-" + uuid,
            "moments-friends-v2-", future + "0", "moments-friends-vX-" + uuid,
            prefix + uuid.replacingOccurrences(of: "-", with: ""), prefix + uuid + "\0"
        ] {
            XCTAssertNil(ChapterFriendsZone(zoneName: name, zoneOwnerName: "01", database: .privateDatabase), name)
            XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: name), .unknown(zoneName: name), name)
        }
    }

    func testFriendOnlyDiscoveryFindsNeitherRoleNorCircle() {
        for name in [current, future, "moments-circle-" + current, "moments-circle-" + future] {
            let shared = ShareRoleDiscovery.SharedZone(zoneName: name, ownerName: "02")
            let owned = ShareRoleDiscovery.PrivateZone(zoneName: name, hasShare: true)
            for snapshot in [
                ShareRoleDiscovery.Snapshot(currentAccountID: "01", sharedZones: [shared]),
                ShareRoleDiscovery.Snapshot(currentAccountID: "01", privateZones: [owned])
            ] {
                XCTAssertEqual(ShareRoleDiscovery.infer(from: snapshot), .none)
                XCTAssertTrue(CircleZoneDiscovery.discover(from: snapshot, includeUnsharedOwned: true).isEmpty)
            }
        }
    }

    func testDiscoveryAndRoutesKeepPairAndCircleInEitherOrder() {
        let oldID = "moments-friends-vx"
        XCTAssertEqual(CircleZoneDiscovery.circleID(fromZoneName: "moments-circle-" + oldID), oldID)
        let pair = ShareRoleDiscovery.SharedZone(zoneName: "moments-shared", ownerName: "03")
        let circle = ShareRoleDiscovery.SharedZone(zoneName: "moments-circle-01", ownerName: "04")
        let friend = ShareRoleDiscovery.SharedZone(zoneName: current, ownerName: "02", shareCreatedAt: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: pair.zoneName), .partnerShared(zoneName: pair.zoneName))
        XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: circle.zoneName), .circle(circleID: "01", zoneName: circle.zoneName))
        for zones in [[friend, pair, circle], [circle, pair, friend]] {
            let snapshot = ShareRoleDiscovery.Snapshot(currentAccountID: "01", sharedZones: zones)
            XCTAssertEqual(ShareRoleDiscovery.infer(from: snapshot), .participant(zoneOwnerName: "03", partnerAccountID: "03"))
            XCTAssertEqual(CircleZoneDiscovery.discover(from: snapshot).map(\.zoneName), [circle.zoneName])
        }
    }

    func testLabEnumerationKeepsItsDatabaseSpecificAllowlist() {
        let lab = "moments-chapter-" + uuid
        XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: lab), .unknown(zoneName: lab))
        let cases: [(String, Bool, Bool)] = [
            (current, false, false), (future, false, false), (current.lowercased(), false, false),
            ("moments-shared", false, true), ("moments-shared-01", false, false),
            ("moments-circle-01", true, true), ("moments-circle-", true, true),
            (lab, true, true), ("moments-chapter", false, false),
            ("moments-own", false, false), ("moments-own-previews", false, false), ("", false, false)
        ]
        for (name, owned, joined) in cases {
            for database in SyncDatabaseScope.allCases {
                XCTAssertEqual(
                    SharingLabZoneWipe.includes(name, in: database, labChapterPrefix: "moments-chapter-"),
                    database == .privateDatabase ? owned : joined, name
                )
            }
        }
    }
}
