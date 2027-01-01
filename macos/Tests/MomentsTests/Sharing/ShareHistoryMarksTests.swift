import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What two people shared whatever chapters were chosen, after that share
/// ended: it stays here, and goes only to the same person again.
@MainActor
final class ShareHistoryMarksTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let old: Set<SyncRecordKey> = [
        SyncRecordKey(.dailyMoment, "post"), SyncRecordKey(.dailyReply, "reply"), SyncRecordKey(.timeCapsule, "letter"),
        SyncRecordKey(.milestoneDate, "date"), SyncRecordKey(.wishlistPlace, "place")
    ]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "ShareHistoryMarksTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func library(partnersPost: String? = nil) throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let context = container.mainContext
        context.insert(DailyMoment(
            id: "post", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", createdAt: t0, updatedAt: t0, remarkText: "Old post"
        ))
        context.insert(DailyReply(id: "reply", dailyMomentID: "post", text: "Old reply"))
        context.insert(TimeCapsule(id: "letter", text: "Old letter", unlockDayKey: "2030-01-01", sealedAt: t0, createdAt: t0, updatedAt: t0))
        context.insert(MilestoneDate(id: "date", title: "Old date", dayKey: "2020-01-01", createdByAccountID: MomentsAccount.localID, createdAt: t0, updatedAt: t0))
        context.insert(WishlistPlace(id: "place", displayName: "Old place", createdAt: t0, updatedAt: t0))
        if let partnersPost {
            context.insert(DailyMoment(
                id: "theirs", circleID: SyncModelCoding.coupleCircleID, authorAccountID: partnersPost,
                authorDisplayName: "Partner", createdAt: t0, updatedAt: t0, remarkText: "Their post"
            ))
        }
        try context.save()
        return container
    }

    private func controller(
        _ container: ModelContainer, settings: SyncStateStore.Settings, phone: Bool = false, name: String = "account"
    ) throws -> (controller: SharingController, store: SyncStateStore) {
        let store = try SyncStateStore(
            folder: SyncStateStore.accountFolder(root: folder.appending(path: name, directoryHint: .isDirectory), accountID: "_me")
        )
        try store.saveSettings(settings)
        let controller = SharingController(phonePushOnly: phone)
        controller.testOnRebuildEngines = { _ in }
        controller.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: store, settings: settings)
        return (controller, store)
    }

    private func syncStore(_ container: ModelContainer) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: container.mainContext, accounts: SyncAccountMap(currentAccountID: "_me"), orphans: SyncOrphanLinks(file: nil),
            dailyCirclesEnabled: { true }, coupleRitualsEnabled: { true }
        )
    }

    private func mark(_ partner: String) -> String { SharingController.accountMark(of: partner) }

    private func history(_ container: ModelContainer) throws -> ShareHistory {
        ShareHistory(try ShareHistoryMarks.entries(in: ModelContext(container)))
    }

    private func gate(partner: String?) -> ShareHistoryGate {
        let gate = ShareHistoryGate()
        gate.update(partner: partner.map(mark), entries: [])
        return gate
    }

    /// The keys a new share with `gate`'s partner would get.
    private func queued(_ container: ModelContainer, _ gate: ShareHistoryGate, phone: Bool = false, chapters: Set<String> = []) async throws -> Set<SyncRecordKey> {
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [.init(
                space: .shared, zoneID: zoneID,
                stateFolder: folder.appending(path: "engine-\(UUID().uuidString)", directoryHint: .isDirectory),
                phonePushOnly: phone, isOwner: true, shareHistory: gate
            )],
            accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_any"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory)),
            deviceID: "device", dailyCirclesEnabled: { true }, coupleRitualsEnabled: { true }
        )
        await engine.testCompleteFetchPass(forZoneID: zoneID)
        if phone {
            await engine.phoneSyncPrepare(saved: [], deleted: [])
        } else {
            _ = await engine.reconcile(sharingScope: .selectedTrips(chapters), localChanges: .unknown)
        }
        let saves: Set<SyncRecordKey> = await engine.testPendingKeys(for: zoneID).saves
        await engine.stop()
        return saves
    }

    private func addPost(_ id: String, at date: Date = .now, to container: ModelContainer) throws {
        container.mainContext.insert(DailyMoment(
            id: id, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me", createdAt: date, updatedAt: date, remarkText: id
        ))
        try container.mainContext.save()
    }

    /// A chapter shares one's own photos, also a picture both have. The
    /// partner's go again only while they are in the share.
    func testAChapterSharesOnesOwnPhotos() async throws {
        let container = try library()
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "trip", name: "Synthetic trip", startDate: t0, endDate: t0)
        context.insert(trip)
        func add(_ id: String, owner: String?, source: String? = nil) {
            let photo = MediaItem(id: id, captureDate: t0, width: 1, height: 1, source: .file, tripID: trip.id, trip: trip, localDayKey: "2023-11-14")
            if let source { photo.sourceRaw = source }
            photo.ownerAccountID = owner
            context.insert(photo)
        }
        add("mine", owner: MomentsAccount.localID)
        add("no-owner", owner: nil)
        add("both-have-it", owner: "_first")
        add("theirs", owner: "_first", source: SyncModelCoding.sharedSourceRaw)
        try context.save()
        let own: Set<String> = ["mine", "no-owner", "both-have-it"]
        func photos(_ gate: ShareHistoryGate) async throws -> Set<String> {
            Set(try await queued(container, gate, chapters: ["trip"]).filter { $0.type == .mediaItem }.map(\.id))
        }
        let second = try await photos(gate(partner: "_second"))
        XCTAssertEqual(second, own)
        let nobody = try await photos(gate(partner: nil))
        XCTAssertEqual(nobody, own)
        let first = try await photos(gate(partner: "_first"))
        XCTAssertEqual(first, own.union(["theirs"]))
        // Another device wrote down that the share with them is over.
        _ = try ShareHistoryMarks.add([.init(.start, partner: mark("_first"), at: t0), .init(.end, partner: mark("_first"), at: .now)], to: container)
        let gone = try await photos(gate(partner: "_first"))
        XCTAssertEqual(gone, own)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 4, "nothing leaves the library")
    }

    /// What was worked out for one partner is not sent once another is in, or
    /// another device says that the share with them is over: saves wait for a
    /// new look (`OwnerScopeDecisionTests`).
    func testWhatIsQueuedWaitsWhenThePartnerChanges() throws {
        let container = try library()
        let (controller, _) = try self.controller(container, settings: .init(partnerAccountID: "_first", role: .owner))
        controller.testNotePartnerAccepted("_first")
        let forFirst = try XCTUnwrap(controller.testOwnerScopeCheck())
        XCTAssertTrue(forFirst())
        controller.testNotePartnerAccepted("_second")
        XCTAssertFalse(forFirst())
        let forSecond = try XCTUnwrap(controller.testOwnerScopeCheck())
        XCTAssertTrue(forSecond())
        ShareHistoryMarks.noteWrite()
        XCTAssertFalse(forSecond())
        XCTAssertTrue(ShareHistoryMarks.noteSaved())
        XCTAssertFalse(ShareHistoryMarks.noteSaved())
    }

    func testAnotherPartnerGetsOnlyWhatIsNewAndTheSameOneEverything() async throws {
        for phone in [false, true] {
            let container = try library()
            let (controller, store) = try self.controller(
                container, settings: .init(partnerAccountID: "_first", role: .owner), phone: phone, name: "account-\(phone)"
            )
            controller.testNotePartnerJoined()
            await controller.testForgetSyncing(removingReceived: false)
            XCTAssertEqual(store.loadShareHistory(), try history(container).entries)
            XCTAssertTrue(try history(container).hasEnded(mark("_first")))
            if phone { XCTAssertEqual(controller.testPendingPhoneSavedKeys.count, 2, "start and end go to this person's other devices") }

            // Came from another device only after the share had ended.
            try addPost("late", at: t0, to: container)
            try addPost("new", to: container)
            let gone: Set<SyncRecordKey> = old.union([SyncRecordKey(.dailyMoment, "late")])
            let new = SyncRecordKey(.dailyMoment, "new")

            let second = try await queued(container, gate(partner: "_second"), phone: phone)
            XCTAssertTrue(second.isDisjoint(with: gone), "phone \(phone): \(second.intersection(gone))")
            XCTAssertTrue(second.contains(new), "phone \(phone)")
            let nobody = try await queued(container, gate(partner: nil), phone: phone)
            XCTAssertTrue(nobody.isDisjoint(with: gone), "phone \(phone): nobody has joined yet")
            let over = try await queued(container, gate(partner: "_first"), phone: phone)
            XCTAssertTrue(over.isDisjoint(with: gone), "phone \(phone): their share is over until they join again")

            let (rejoined, _) = try self.controller(
                container, settings: .init(partnerAccountID: "_first", role: .owner), phone: phone, name: "account-\(phone)"
            )
            rejoined.testLoadShareHistory()
            rejoined.testNotePartnerJoined()
            XCTAssertFalse(try history(container).hasEnded(mark("_first")))
            let first = try await queued(container, rejoined.shareHistoryGate, phone: phone)
            // The phone sends a reply once the zone has its post.
            let again: Set<SyncRecordKey> = phone ? gone.subtracting([SyncRecordKey(.dailyReply, "reply")]) : gone
            XCTAssertTrue(first.isSuperset(of: again), "phone \(phone): \(again.subtracting(first))")
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 3, "nothing leaves the library")
        }
    }

    /// Written and saved in one go, entries leave nothing for a later save to
    /// tell: what one sync worked out would count as out of date at its end.
    func testEntriesSavedAtOnceDoNotStopALaterSync() throws {
        let container = try library()
        ShareHistoryMarks.noteSaved()
        let before: UInt64 = ShareHistoryMarks.writeCount
        let added = try ShareHistoryMarks.add([.init(.start, partner: mark("_first"), at: t0)], to: container)
        XCTAssertEqual(added.count, 1)
        XCTAssertNotEqual(ShareHistoryMarks.writeCount, before, "what was worked out before they were written waits")
        XCTAssertFalse(ShareHistoryMarks.noteSaved())
    }

    func testAShareNobodyJoinedHoldsNothing() async throws {
        let container = try library()
        let (controller, _) = try self.controller(container, settings: .init(role: .owner))
        await controller.testForgetSyncing(removingReceived: false)
        XCTAssertTrue(try history(container).entries.isEmpty)
        let all = try await queued(container, gate(partner: "_first"))
        XCTAssertTrue(all.isSuperset(of: old))
    }

    func testWhatAnInterruptedEndLeftOutIsWrittenAtLaunch() throws {
        let container = try library()
        let (controller, store) = try self.controller(container, settings: .init())
        try store.saveShareHistory([.init(.start, partner: mark("_first"), at: t0)])
        controller.testLoadShareHistory()
        XCTAssertTrue(try history(container).hasEnded(mark("_first")))
        XCTAssertEqual(store.loadShareHistory(), try history(container).entries)
    }

    /// The library is an older one again, without the entries; the list
    /// beside the settings puts them back.
    func testARestoredLibraryGetsItsEntriesBack() async throws {
        let container = try library()
        let (controller, store) = try self.controller(container, settings: .init(partnerAccountID: "_second", role: .owner))
        try store.saveShareHistory([
            .init(.start, partner: mark("_first"), at: t0), .init(.end, partner: mark("_first"), at: t0.addingTimeInterval(10)),
            .init(.start, partner: mark("_second"), at: t0.addingTimeInterval(20))
        ])
        controller.testLoadShareHistory()
        XCTAssertEqual(try history(container).entries.count, 3)
        let second = try await queued(container, controller.shareHistoryGate)
        XCTAssertTrue(second.isDisjoint(with: old))
    }

    func testAnOlderLibraryCountsAsSharedWithWhomItHoldsThingsFrom() throws {
        // Nobody shares now, or an invitation was open during the update.
        for role in [nil, SyncStateStore.Role.owner] {
            let container = try library(partnersPost: "_first")
            let (controller, store) = try self.controller(container, settings: .init(role: role), name: "account-\(role?.rawValue ?? "none")")
            controller.testLoadShareHistory()
            XCTAssertTrue(try history(container).hasEnded(mark("_first")))
            XCTAssertTrue(try history(container).holds(madeAt: t0, from: mark("_second")))
            XCTAssertFalse(try history(container).holds(madeAt: t0, from: mark("_first")))
            let before = store.loadShareHistory()
            controller.testLoadShareHistory()
            XCTAssertEqual(store.loadShareHistory(), before, "looked for once")
        }
    }

    /// Nor does an invitation that was withdrawn before anyone joined count.
    func testALibraryNobodySharedStaysFree() throws {
        let container = try library()
        let (controller, store) = try self.controller(container, settings: .init())
        try FileManager.default.createDirectory(
            at: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner), withIntermediateDirectories: true
        )
        controller.testLoadShareHistory()
        XCTAssertEqual(store.loadShareHistory(), [])
        XCTAssertTrue(try history(container).entries.isEmpty)
    }

    /// Nothing says who it was: it stays here and goes to nobody.
    func testAShareLeftLongAgoWithSomebodyUnknown() throws {
        let container = try library()
        let (controller, store) = try self.controller(container, settings: .init())
        try FileManager.default.createDirectory(
            at: SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant), withIntermediateDirectories: true
        )
        controller.testLoadShareHistory()
        XCTAssertTrue(try history(container).holds(madeAt: t0, from: mark("_first")))
    }

    func testWhoeverChangedSomethingWasInTheShare() throws {
        let container = try library()
        let place = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<WishlistPlace>()).first)
        place.updatedBy = "_first"
        try container.mainContext.save()
        XCTAssertEqual(try ShareHistoryMarks.otherPeople(in: container, account: "_me"), ["_first"])
    }

    /// The person used this library with another account of theirs before.
    func testAnEarlierAccountOfOnesOwnIsNotSomebodyElse() throws {
        for joinedOne in [false, true] { try checkEarlierAccount(joinedOne: joinedOne) }
    }

    /// `joinedOne`: with that account they once were in somebody's share.
    private func checkEarlierAccount(joinedOne: Bool) throws {
        let container = try library()
        container.mainContext.insert(Memory(text: "Mine", updatedBy: "_me-before", mediaID: "photo"))
        try container.mainContext.save()
        let root = folder.appending(path: "root-\(joinedOne)", directoryHint: .isDirectory)
        let before: URL = SyncStateStore.accountFolder(root: root, accountID: "_me-before")
        _ = try SyncStateStore(folder: before)
        if joinedOne { _ = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: before, role: .participant)) }
        let store = try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: "_me"))
        let controller = SharingController(phonePushOnly: false)
        controller.testConfigureAccountSwitchState(container: container, accountID: "_me", settingsStore: store)
        controller.testLoadShareHistory()
        XCTAssertEqual(try history(container).holds(madeAt: t0, from: mark("_second")), joinedOne)
    }

    /// Only another name says that the partner is gone.
    func testAnAcceptedPartnerWithoutANameIsNotGone() throws {
        let container = try library()
        let (controller, store) = try self.controller(container, settings: .init(partnerAccountID: "_first", role: .owner))
        controller.testNotePartnerAccepted("_first")
        controller.testNotePartnerAccepted(nil)
        XCTAssertFalse(try history(container).hasEnded(mark("_first")))
        XCTAssertEqual(store.loadSettings().partnerAccountID, "_first")
        controller.testNotePartnerAccepted("_second")
        XCTAssertTrue(try history(container).hasEnded(mark("_first")))
        XCTAssertEqual(try history(container).partner(at: .now), mark("_second"))
        XCTAssertEqual(store.loadSettings().partnerAccountID, "_second")
    }

    func testAnotherShareFoundAfterBeingAwayEndsTheOneKnown() throws {
        let container = try library()
        let (controller, store) = try self.controller(
            container, settings: .init(partnerAccountID: "_first", role: .owner, sharingSince: t0.addingTimeInterval(-100))
        )
        controller.testNotePartnerJoined()
        controller.testNoteSharingSince(t0.addingTimeInterval(-99.6))
        XCTAssertFalse(try history(container).hasEnded(mark("_first")), "the same share, its date read with less precision")
        controller.testNoteSharingSince(t0.addingTimeInterval(100))
        XCTAssertTrue(try history(container).hasEnded(mark("_first")))
        XCTAssertNil(store.loadSettings().partnerAccountID, "who is in the new share is read from iCloud")
    }

    func testEntriesTravelAndAreNeverTakenBack() throws {
        let container = try library()
        let entries = try ShareHistoryMarks.add(
            [.init(.start, partner: "digest", at: t0), .init(.end, partner: "digest", at: t0.addingTimeInterval(1))], to: container
        )
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(try ShareHistoryMarks.add(try history(container).entries, to: container), [], "once is enough")
        let here = syncStore(container)
        let records: [SyncRecord] = try here.allRecords().filter { entries.contains($0.key) }
        XCTAssertEqual(records.count, 2)

        let other = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(other)
        let there = syncStore(other)
        records.forEach(there.apply)
        try there.save()
        XCTAssertEqual(try history(other), try history(container))
        for key in entries { XCTAssertEqual(there.applyDeletion(key), []) }
        try there.save()
        XCTAssertEqual(try history(other).entries.count, 2)
    }

    func testANewDeviceWaitsForItsOwnZoneBeforeOlderThingsGo() throws {
        let container = try library()
        let gate = self.gate(partner: "_first")
        gate.enginesStart(hasOwnZone: true)
        try addPost("new", at: .now.addingTimeInterval(60), to: container)
        let store = syncStore(container)
        for key in old {
            XCTAssertTrue(store.isHeld(key, by: gate), "\(key)")
            XCTAssertFalse(store.isHeld(key, by: gate, forGood: true), "\(key) stays queued meanwhile")
        }
        XCTAssertFalse(store.isHeld(SyncRecordKey(.dailyMoment, "new"), by: gate))
        XCTAssertFalse(store.isHeld(SyncRecordKey(.memory, "any"), by: gate))
        XCTAssertTrue(gate.noteOwnZoneRead())
        XCTAssertFalse(gate.noteOwnZoneRead())
        for key in old { XCTAssertFalse(store.isHeld(key, by: gate), "\(key)") }
    }

    /// Entries the own zone brings count at once, although the gate looked at
    /// the library a moment ago.
    func testWhatTheOwnZoneBringsCountsAtOnce() throws {
        let container = try library()
        let gate = self.gate(partner: "_second")
        gate.enginesStart(hasOwnZone: true)
        let store = syncStore(container)
        for key in old { XCTAssertTrue(store.isHeld(key, by: gate), "\(key)") }

        let other = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(other)
        _ = try ShareHistoryMarks.add([
            .init(.start, partner: mark("_first"), at: t0), .init(.end, partner: mark("_first"), at: t0.addingTimeInterval(10))
        ], to: other)
        try syncStore(other).allRecords().filter { $0.type == .peopleGroup }.forEach(store.apply)
        try store.save()
        _ = gate.noteOwnZoneRead()
        for key in old { XCTAssertTrue(store.isHeld(key, by: gate), "\(key)") }
    }

    /// Another own device ended the share; this one still has its settings.
    func testAnEndHeardFromTheOwnZoneCountsBeforeTheShareIsRead() throws {
        let container = try library()
        let gate = self.gate(partner: "_first"), store = syncStore(container)
        for key in old { XCTAssertFalse(store.isHeld(key, by: gate), "\(key)") }
        _ = try ShareHistoryMarks.add([
            .init(.start, partner: mark("_first"), at: t0.addingTimeInterval(-10)), .init(.end, partner: mark("_first"), at: t0.addingTimeInterval(10)),
            .init(.start, partner: mark("_second"), at: t0.addingTimeInterval(20))
        ], to: container)
        for key in old { XCTAssertTrue(store.isHeld(key, by: gate), "\(key)") }
    }

    func testThePartnersOwnOlderThingsAndRepliesToThemGo() throws {
        let container = try library(partnersPost: "_second")
        container.mainContext.insert(DailyReply(id: "mine", dailyMomentID: "theirs", text: "Nice"))
        try container.mainContext.save()
        _ = try ShareHistoryMarks.add([
            .init(.start, partner: mark("_first"), at: t0.addingTimeInterval(-10)), .init(.end, partner: mark("_first"), at: t0.addingTimeInterval(10))
        ], to: container)
        let gate = self.gate(partner: "_second"), store = syncStore(container)
        XCTAssertFalse(store.isHeld(SyncRecordKey(.dailyMoment, "theirs"), by: gate))
        XCTAssertFalse(store.isHeld(SyncRecordKey(.dailyReply, "mine"), by: gate))
        for key in old { XCTAssertTrue(store.isHeld(key, by: gate), "\(key)") }
    }

    /// An invited person with only an iPhone has no own zone, and never gets
    /// one: iCloud's answer ends the wait.
    func testAnInvitedPersonsIPhoneWithoutAnOwnZoneDoesNotWaitForEver() async throws {
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        for hasZone in [false, true] {
            let container = try library()
            let gate = self.gate(partner: "_first")
            gate.enginesStart(hasOwnZone: true)
            let own = try CloudSyncEngine.makeForTesting(
                container: container, scope: .privateDatabase,
                zones: [.init(
                    space: .own, zoneID: ownZone, stateFolder: folder.appending(path: "own-\(hasZone)"), phonePushOnly: true, isPartner: true,
                    shareHistory: gate, othersTripsProvider: { [] }, sharedZoneReadyProvider: { true }, recordNameKey: Data(repeating: 0x55, count: 32)
                )],
                accounts: SyncAccountMap(currentAccountID: "_me", partnerAccountID: "_first"),
                previews: SharedPreviewFiles(folder: folder.appending(path: "previews")), deviceID: "phone"
            )
            let board = PlaceBoard()
            await own.setPlaceBoard(board)
            await own.testAttachFakeSyncBackend(FakeCloudSyncBackend(initialZones: hasZone ? [ownZone] : []))
            await own.start()
            for _ in 0..<2 {
                board.beginPass()
                _ = await own.syncNow()
                board.endPass()
            }
            XCTAssertFalse(syncStore(container).isHeld(SyncRecordKey(.dailyMoment, "post"), by: gate), "own zone: \(hasZone)")
            await own.stop()
        }
    }
}
