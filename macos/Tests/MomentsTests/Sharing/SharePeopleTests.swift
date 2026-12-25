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
        // Shared with before links could go to anybody else.
        SharedPerson(id: .first, state: .joined, tripIDs: trips, since: Date(timeIntervalSince1970: 1_796_000_000))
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

    func testTheBannerSkipsChaptersSomebodySees() {
        let sharing = FakePeopleSharing(people: [guest("j", .joined, trips: ["a"]), guest("w", .waiting, trips: ["b"]), guest("l", .left, trips: ["c"])])
        XCTAssertEqual(SharePeople.sharedTripIDs(by: sharing), ["a", "b"])
        XCTAssertEqual(SharePeople.sharedTripIDs(by: nil), [])
    }

    func testTheButtonAsksOnlyWhenThereIsSomebodyToChoose() {
        let off = FakePeopleSharing(people: [guest("l", .left)])
        off.canInvite = false
        XCTAssertFalse(SharePeople.asks(off, phase: .notShared), "an empty picker would open")
        off.people.append(guest("j", .joined))
        XCTAssertTrue(SharePeople.asks(off, phase: .notShared), "nobody could be ticked or taken off")
        let on = FakePeopleSharing()
        XCTAssertTrue(SharePeople.asks(on, phase: .notShared))
        XCTAssertFalse(SharePeople.asks(on, phase: .signedOut), "today's button says to sign in")
        XCTAssertFalse(SharePeople.asks(on, phase: .unavailable))
    }

    func testNeitherOneselfNorThePartnerWhoIsInIsOffered() {
        func entry(_ id: String?, _ name: String?) -> PeopleStripEntry {
            PeopleStripEntry(id: id ?? "group", personID: id, clusterID: nil, name: name, cover: nil, mediaIDs: ["m"])
        }
        let relations = PersonRelations(["me": .kind(.me), "love": .kind(.partner)])
        let found: [PeopleStripEntry] = [entry("me", "Synthetic Me"), entry("love", "Synthetic Kai"), entry("friend", "Synthetic Lea"), entry(nil, nil)]
        let sharing = FakePeopleSharing(people: [partner()])
        XCTAssertEqual(SharePeople.offered(found, relations: relations, by: sharing).map(\.personID), ["friend"])
        sharing.people = []
        XCTAssertEqual(SharePeople.offered(found, relations: relations, by: sharing).map(\.personID), ["love", "friend"])
        sharing.canInvite = false
        XCTAssertEqual(SharePeople.offered(found, relations: relations, by: sharing).count, 0)
    }

    /// Whose chapters are unknown may be sharing any of them: today's badge
    /// and button stay out of it, and the person can still be stopped.
    func testUnknownChaptersAreNotClaimed() {
        var unread = guest("u", .joined, trips: [])
        unread.knowsTrips = false
        let sharing = FakePeopleSharing(people: [unread])
        XCTAssertEqual(SharePeople.sharedTripIDs(by: sharing), [])
        XCTAssertTrue(SharePeople.asks(sharing, phase: .notShared))
        XCTAssertNotNil(PeopleSharingText.waitingForLedger(sharing))
    }

    func testNoNumberWhileAChapterIsNotHere() {
        let person = partner(trips: ["a", "missing"])
        let host = SharedPerson(id: .host("h"), state: .joined, isMine: false, tripIDs: ["a", "missing"])
        let sharing = FakePeopleSharing(people: [person, host])
        sharing.hasEveryOwnChapter = false
        let some: SharedPerson = SharePeople.counted(person, existing: ["a", "b"], in: sharing)
        XCTAssertFalse(some.knowsTrips)
        XCTAssertEqual(PeopleSharingText.line(for: some, showsSync: false), "")
        XCTAssertEqual(SharePeople.counted(person, existing: ["a", "b", "missing"], in: sharing), person)

        // Everything is here, so the missing one was deleted; not so for
        // somebody else's chapters.
        sharing.hasEveryOwnChapter = true
        XCTAssertEqual(SharePeople.counted(person, existing: ["a", "b"], in: sharing).tripIDs, ["a"])
        XCTAssertTrue(SharePeople.counted(person, existing: ["a", "b"], in: sharing).knowsTrips)
        XCTAssertFalse(SharePeople.counted(host, existing: ["a", "b"], in: sharing).knowsTrips)
    }

    /// Whoever takes the first link is `.first`: not the partner by that alone.
    func testAFirstLinkForSomebodyElseIsNotCalledThePartner() {
        let somebody = SharedPerson(id: .first, state: .joined, tripIDs: ["a"], since: Date(timeIntervalSince1970: 1_800_000_000))
        let sharing = FakePeopleSharing(people: [somebody, guest("j", .joined)])
        let names: [String] = SharePeople.others(seeing: "a", besides: .guest("j"), in: sharing, partnerName: "Synthetic Kai")
        XCTAssertEqual(names.count, 1)
        XCTAssertFalse(names.contains("Synthetic Kai"))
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
        return try drawn(page)
    }

    func testChaptersWithoutADateKeepTheirOrder() throws {
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        for id in ["c", "a", "d", "b"] { context.insert(Trip(id: id, name: id)) }
        context.insert(Trip(id: "z", name: "z", startDate: Date(timeIntervalSince1970: 2_000)))
        context.insert(Trip(id: "y", name: "y", startDate: Date(timeIntervalSince1970: 1_000)))
        try context.save()
        let ids: [String] = try context.fetch(FetchDescriptor<Trip>(sortBy: SharingSettingsSections.tripOrder)).map(\.id)
        XCTAssertEqual(ids, ["z", "y", "a", "b", "c", "d"])
    }

    /// The row of a person must not say more than the Sync section below it.
    func testNobodyIsUpToDateBeforeTheFirstPass() {
        var status = CloudSyncEngine.Status()
        XCTAssertEqual(PeopleSharingText.syncLine(SharedPerson.Sync(status)), String(localized: "Waiting for the first sync"))
        status.pendingCount = 2
        XCTAssertEqual(PeopleSharingText.syncLine(SharedPerson.Sync(status)), String(localized: "\(2) changes waiting to be sent"))
        status.pendingCount = 0
        status.lastSync = .now
        XCTAssertEqual(PeopleSharingText.syncLine(SharedPerson.Sync(status)), String(localized: "Up to date", table: "Sharing"))
        // Waiting would not help, whether or not a pass ran.
        status.needsUpdate = true
        for last in [Date.now, nil] {
            status.lastSync = last
            XCTAssertEqual(PeopleSharingText.syncLine(SharedPerson.Sync(status)), String(localized: "Update Moments to keep syncing"))
        }
    }

    /// Syncing goes on in the background: no chapter is drawn again for it.
    func testSyncingChangesNothingForTheChapterPages() {
        let sharing = FakePeopleSharing(people: [partner(), guest("j", .joined)])
        func shown() -> SharedWithPeople {
            SharedWithPeople(asks: SharePeople.asks(sharing, phase: .invited), tripIDs: SharePeople.sharedTripIDs(by: sharing))
        }
        let before: SharedWithPeople = shown()
        sharing.people[0].sync = SharedPerson.Sync(isSyncing: true, pendingCount: 7)
        XCTAssertEqual(shown(), before)
        sharing.people[1].tripIDs.insert("b")
        XCTAssertNotEqual(shown(), before)
    }

    /// Someone who left is still listed while no more people can be invited:
    /// today's page to invite the partner has to stay.
    func testThePartnerCanStillBeInvitedBesideSomeoneWhoLeft() throws {
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SharePeopleTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let sharing = SharingController()
        let store: SyncStateStore = try SyncStateStore(folder: folder)
        sharing.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: store, settings: SyncStateStore.Settings())
        let off = FakePeopleSharing(people: [guest("l", .left)])
        off.canInvite = false
        func height(_ people: (any PeopleSharing)?) -> CGFloat {
            let page = Form { SharingSettingsSections() }
                .formStyle(.columns)
                .environment(sharing)
                .environment(\.peopleSharing, people)
                .modelContainer(container)
                .frame(width: 620)
            return NSHostingView(rootView: page).fittingSize.height
        }
        let today: CGFloat = height(nil)
        XCTAssertGreaterThan(height(off), today, "the person who left took the place of today's page")
    }

    private func drawn(_ page: some View) throws -> Data {
        let host = NSHostingView(rootView: page)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 620, height: 1200)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.tiffRepresentation)
    }
}
