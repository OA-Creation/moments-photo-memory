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
    private func queued(_ container: ModelContainer, _ gate: ShareHistoryGate, phone: Bool = false) async throws -> Set<SyncRecordKey> {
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
            _ = await engine.reconcile(sharingScope: .selectedTrips([]), localChanges: .unknown)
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
}
