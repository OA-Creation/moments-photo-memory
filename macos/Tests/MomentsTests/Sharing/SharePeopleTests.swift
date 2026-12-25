import AppKit
import MomentsCore
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

/// Sharing with chosen people on the Mac: when its pages show, and that until
/// then nothing looks different.
@MainActor
final class SharePeopleTests: XCTestCase {
    private func partner(trips: Set<String> = ["a"]) -> SharedPerson {
        SharedPerson(id: .first, state: .joined, tripIDs: trips)
    }

    private func guest(_ id: String, _ state: SharedPerson.State, trips: Set<String> = ["a"], isMine: Bool = true) -> SharedPerson {
        SharedPerson(id: .guest(id), state: state, isMine: isMine, tripIDs: trips)
    }

    func testOnlyThoseWhoJoinedGetATick() {
        let host = SharedPerson(id: .host("h"), state: .joined, isMine: false, tripIDs: ["a"])
        let sharing = FakePeopleSharing(people: [partner(), guest("w", .waiting), guest("l", .left), guest("c", .closing), host])
        XCTAssertEqual(SharePeople.joined(sharing).map(\.id), [.first, .guest("c")])
    }

    func testTheBadgeFollowsWhoSeesTheChapter() {
        let sharing = FakePeopleSharing(people: [guest("w", .waiting, trips: ["a"]), guest("l", .left, trips: ["b"])])
        XCTAssertTrue(SharePeople.isShared("a", by: sharing))
        XCTAssertFalse(SharePeople.isShared("b", by: sharing), "someone who left still counts")
        XCTAssertFalse(SharePeople.isShared("a", by: nil))

        // Off, with today's partner alone: today's own badge decides.
        let off = FakePeopleSharing(people: [partner()])
        off.canInvite = false
        XCTAssertFalse(SharePeople.isShared("a", by: off))
    }

    func testOnlyJoinedOthersWhoSeeTheChapterAreNamed() {
        let sharing = FakePeopleSharing(people: [
            partner(), guest("j", .joined), guest("w", .waiting), guest("x", .joined, trips: ["b"]),
        ])
        XCTAssertEqual(SharePeople.others(seeing: "a", besides: .guest("j"), in: sharing, partnerName: "Synthetic Kai"), ["Synthetic Kai"])
        XCTAssertEqual(SharePeople.others(seeing: "b", besides: .guest("x"), in: sharing, partnerName: ""), [])
    }

    /// With the feature off and nobody but today's partner, Settings › Sharing
    /// draws the very same picture as without the feature, in every state.
    func testOffDrawsTheSamePageAsWithoutTheFeature() throws {
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("share-people-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let off = FakePeopleSharing(people: [partner()])
        off.canInvite = false
        let on = FakePeopleSharing(people: [partner()])

        let roles: [SyncStateStore.Role?] = [nil, .owner, .participant]
        for role in roles {
            let phase: String = role.map { "\($0)" } ?? "not shared"
            var settings = SyncStateStore.Settings()
            settings.role = role
            let sharing = SharingController()
            let store: SyncStateStore = try SyncStateStore(folder: folder)
            sharing.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: store, settings: settings)
            let without: Data = try picture(sharing, people: nil, container: container)
            XCTAssertEqual(try picture(sharing, people: nil, container: container), without, "\(phase): the page does not draw the same twice")
            XCTAssertEqual(try picture(sharing, people: off, container: container), without, "\(phase): the page changed while the feature is off")
            XCTAssertNotEqual(try picture(sharing, people: on, container: container), without, "\(phase): the new page does not show")
        }
    }

    private func picture(_ sharing: SharingController, people: (any PeopleSharing)?, container: ModelContainer) throws -> Data {
        let page = Form { SharingSettingsSections() }
            .formStyle(.grouped)
            .environment(sharing)
            .environment(\.peopleSharing, people)
            .modelContainer(container)
            .preferredColorScheme(.light)
        let host = NSHostingView(rootView: page)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 620, height: 1200)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.tiffRepresentation)
    }
}
