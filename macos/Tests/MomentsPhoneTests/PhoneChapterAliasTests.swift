import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

final class PhoneChapterAliasTests: XCTestCase {
    @MainActor
    func testMenuVisibilityForPartnerVsOwnerAndUnshared() throws {
        let partnerOnShared = PhoneChapterMenuPolicy.availability(canSetPrivateAlias: true, isReceivedByPartner: true)
        XCTAssertTrue(partnerOnShared.showsRenameForMe, "Partner on a received shared chapter must see Rename for me…")
        XCTAssertFalse(partnerOnShared.showsRename, "Partner on a received shared chapter must not see Rename")
        XCTAssertFalse(partnerOnShared.showsCoverControls, "Partner on a received shared chapter must not see cover controls")

        let partnerBeforeSync = PhoneChapterMenuPolicy.availability(canSetPrivateAlias: false, isReceivedByPartner: true)
        XCTAssertFalse(partnerBeforeSync.showsRenameForMe, "Rename for me… waits until the share's trip list has synced")
        XCTAssertFalse(partnerBeforeSync.showsRename, "Partner must not see Rename before the share has synced")
        XCTAssertFalse(partnerBeforeSync.showsCoverControls, "Partner must not see cover controls before the share has synced")

        let ownerOrUnshared = PhoneChapterMenuPolicy.availability(canSetPrivateAlias: false, isReceivedByPartner: false)
        XCTAssertFalse(ownerOrUnshared.showsRenameForMe, "Owner must never see Rename for me…")
        XCTAssertTrue(ownerOrUnshared.showsRename, "Owner keeps real Rename")
        XCTAssertTrue(ownerOrUnshared.showsCoverControls, "Owner keeps cover controls")

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-alias-menu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var ownerSettings = SyncStateStore.Settings()
        ownerSettings.role = .owner
        let ownerSharing = SharingController(phonePushOnly: true)
        ownerSharing.testConfigureLifecycleState(
            container: container,
            settingsStore: try SyncStateStore(folder: tempRoot.appendingPathComponent("owner")),
            settings: ownerSettings,
            phase: .shared(isOwner: true)
        )
        ownerSharing.testSetSyncedSharedTripIDs(["t-shared"])
        XCTAssertFalse(ownerSharing.canSetPrivateChapterName(for: "t-shared"), "Owner role must never satisfy canSetPrivateChapterName")
        XCTAssertFalse(
            PhoneChapterMenuPolicy.availability(canSetPrivateAlias: ownerSharing.canSetPrivateChapterName(for: "t-shared"), isReceivedByPartner: false).showsRenameForMe,
            "Owner menu must never show Rename for me…"
        )

        var partnerSettings = SyncStateStore.Settings()
        partnerSettings.role = .participant
        let partnerSharing = SharingController(phonePushOnly: true)
        partnerSharing.testConfigureLifecycleState(
            container: container,
            settingsStore: try SyncStateStore(folder: tempRoot.appendingPathComponent("partner")),
            settings: partnerSettings,
            phase: .shared(isOwner: false)
        )
        partnerSharing.testSetSyncedSharedTripIDs(["t-shared"])
        XCTAssertTrue(partnerSharing.canSetPrivateChapterName(for: "t-shared"), "Partner on synced shared trip must satisfy canSetPrivateChapterName")
        XCTAssertFalse(partnerSharing.canSetPrivateChapterName(for: "t-own-private"), "Partner's own unshared chapter must not use private alias flow")
    }

    /// M2: on the partner's iPhone a received chapter keeps real rename and cover
    /// locked while the share's trip list has not synced yet (cold launch, offline).
    @MainActor
    func testPartnerCannotEditRealNameOrCoverBeforeTheShareHasSynced() async throws {
        let wasReplica = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplica }
        let previousCurrent = SharingController.current
        defer { SharingController.current = previousCurrent }

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let targetID = try XCTUnwrap(session.demo?.chapterIDs.first)
        let ctx = ModelContext(session.container)
        let trip = try XCTUnwrap(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == targetID }, in: ctx))
        trip.updatedBy = "partner-owner-account"
        XCTAssertTrue(ctx.saveOrReport())

        let partner = SharingController(phonePushOnly: true)
        partner.configureForPrivateChapterNameTests(container: session.container, isOwner: false, syncedSharedTripIDs: [])
        SharingController.current = partner
        session.shelf.privateChapterNames = .live(partner)
        let built = await waitForShelf(session.shelf)
        XCTAssertTrue(built, "ChapterShelf did not build")
        let card = try XCTUnwrap(session.shelf.cards.first(where: { $0.id == targetID }))

        XCTAssertFalse(session.shelf.canSetPrivateChapterName(for: targetID), "Not synced yet: no private name")
        XCTAssertTrue(session.shelf.isReceivedByPartner(targetID))
        XCTAssertFalse(session.shelf.canEditRealChapterMetadata(for: targetID))
        let policy = PhoneChapterMenuPolicy.availability(
            canSetPrivateAlias: session.shelf.canSetPrivateChapterName(for: targetID),
            isReceivedByPartner: session.shelf.isReceivedByPartner(targetID)
        )
        XCTAssertFalse(policy.showsRename)
        XCTAssertFalse(policy.showsCoverControls)
        session.shelf.setChapterCover(card.coverPhotoIDs.last, forChapter: targetID)
        XCTAssertFalse(session.shelf.hasManualCover(for: targetID), "Partner must not set the cover before the share has synced")
        XCTAssertFalse(session.shelf.renameChapter(id: targetID, to: "Not Hers To Rename"))
        let stored = try XCTUnwrap(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == targetID }, in: ModelContext(session.container)))
        XCTAssertNil(stored.overrideName)

        // The owner's device keeps both.
        let owner = SharingController(phonePushOnly: true)
        owner.configureForPrivateChapterNameTests(container: session.container, isOwner: true, syncedSharedTripIDs: [targetID])
        SharingController.current = owner
        session.shelf.privateChapterNames = .live(owner)
        XCTAssertFalse(session.shelf.isReceivedByPartner(targetID))
        XCTAssertTrue(session.shelf.canEditRealChapterMetadata(for: targetID))
    }

    @MainActor
    private func waitForShelf(_ shelf: ChapterShelf, timeout: TimeInterval = 8) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await shelf.refresh(), shelf.isBuilt { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return shelf.isBuilt
    }

    @MainActor
    func testShelfTitleResolutionSearchGreyLineAndOwnerFallback() async throws {
        let wasReplica = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplica }

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let targetID = try XCTUnwrap(session.demo?.chapterIDs.first)
        let ctx = ModelContext(session.container)
        let received: Set<String> = [targetID]
        session.shelf.privateChapterNames = ChapterShelf.PrivateChapterNameBridge(
            canSetAlias: { received.contains($0) },
            ledger: { CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(session.container)) },
            setAlias: { alias, tripID, realName in
                guard received.contains(tripID) else { return false }
                let writeCtx = ModelContext(session.container)
                guard let encoded = try? CrossDeviceSyncKeys.setPrivateChapterName(
                    alias, for: tripID, realName: realName, viewerIsOwner: false, in: writeCtx
                ), writeCtx.saveOrReport() else { return false }
                LibraryDecisions.shared.applyPersistedValue(
                    encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey,
                    container: session.container, postNotification: true
                )
                return true
            }
        )
        let built = await waitForShelf(session.shelf)
        XCTAssertTrue(built, "ChapterShelf did not build")
        let beforeCard = try XCTUnwrap(session.shelf.cards.first(where: { $0.id == targetID }))
        let realName = beforeCard.realName
        XCTAssertFalse(beforeCard.isAliased)
        XCTAssertTrue(session.shelf.canSetPrivateChapterName(for: targetID))
        XCTAssertFalse(session.shelf.canEditRealChapterMetadata(for: targetID))

        // Partner cannot mutate real Trip.name or cover on a received shared chapter (Q3).
        // A partner rename is routed into her private name, never into Trip.name / overrideName.
        XCTAssertTrue(session.shelf.renameChapter(id: targetID, to: "Routed Into Alias"))
        XCTAssertEqual(session.shelf.cards.first(where: { $0.id == targetID })?.name, "Routed Into Alias")
        let untouched = try XCTUnwrap(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == targetID }, in: ModelContext(session.container)))
        XCTAssertEqual(untouched.effectiveName, realName)
        XCTAssertNil(untouched.overrideName)
        session.shelf.setChapterCover(beforeCard.coverPhotoIDs.first, forChapter: targetID)
        XCTAssertFalse(session.shelf.hasManualCover(for: targetID))

        // Setting private alias updates displayTitle across card & chapter while keeping realName & Trip untouched.
        XCTAssertTrue(session.shelf.setPrivateChapterName("Our Autumn Walk", forChapter: targetID))
        let aliasedCard = try XCTUnwrap(session.shelf.cards.first(where: { $0.id == targetID }))
        XCTAssertEqual(aliasedCard.name, "Our Autumn Walk")
        XCTAssertEqual(aliasedCard.realName, realName)
        XCTAssertTrue(aliasedCard.isAliased)
        XCTAssertEqual(session.shelf.chapter(id: targetID)?.name, "Our Autumn Walk")

        // Grey line shows owner display name when present, and falls back when absent.
        let namedOwner = PhoneChapterAliasOwnerName.resolve(partnerName: "  Lin  ", people: nil)
        XCTAssertEqual(namedOwner, "Lin")
        let namedGrey = try XCTUnwrap(ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: realName, ownerDisplayName: namedOwner))
        XCTAssertTrue(namedGrey.contains("Lin") && namedGrey.contains(realName))
        let unnamedGrey = try XCTUnwrap(ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: realName, ownerDisplayName: nil))
        XCTAssertTrue(unnamedGrey.contains(realName))
        XCTAssertFalse(unnamedGrey.contains("Lin"))

        // Search matches both alias and real name.
        let doc = ChaptersPage.makeSearchDocument(for: aliasedCard, chapter: session.shelf.chapter(id: targetID))
        XCTAssertTrue(doc.matches(query: "Autumn Walk"), "Search must hit private alias")
        XCTAssertTrue(doc.matches(query: realName), "Search must hit real shared chapter name")

        // Leak guard: SwiftData Trip and SyncModelCoding.record(trip) carry only the real name.
        let trip = try XCTUnwrap(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == targetID }, in: ctx))
        XCTAssertEqual(ChapterDisplayTitleResolver.realTitleForSharing(trip), realName)
        let wireRecord = SyncModelCoding.record(trip)
        XCTAssertEqual(wireRecord.string("name"), trip.name)
        XCTAssertNil(wireRecord.string("overrideName"))
        XCTAssertNotEqual(wireRecord.string("name"), "Our Autumn Walk")

        // Restoring removes alias and restores realName.
        XCTAssertTrue(session.shelf.setPrivateChapterName(nil, forChapter: targetID))
        let restoredCard = try XCTUnwrap(session.shelf.cards.first(where: { $0.id == targetID }))
        XCTAssertEqual(restoredCard.name, realName)
        XCTAssertFalse(restoredCard.isAliased)
        let restoredDoc = ChaptersPage.makeSearchDocument(for: restoredCard, chapter: session.shelf.chapter(id: targetID))
        XCTAssertFalse(restoredDoc.matches(query: "Autumn Walk"))
    }

    @MainActor
    func testNQ2ExportsShareExtensionAndWidgetSnapshotsUsePartnerAliasAndNeverLeakToOwner() async throws {
        let wasReplica = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplica }

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let targetID = try XCTUnwrap(session.demo?.chapterIDs.first)
        session.shelf.privateChapterNames = ChapterShelf.PrivateChapterNameBridge(
            canSetAlias: { $0 == targetID },
            ledger: { CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(session.container)) },
            setAlias: { alias, tripID, realName in
                guard tripID == targetID else { return false }
                let ctx = ModelContext(session.container)
                guard let encoded = try? CrossDeviceSyncKeys.setPrivateChapterName(
                    alias, for: tripID, realName: realName, viewerIsOwner: false, in: ctx
                ), ctx.saveOrReport() else { return false }
                LibraryDecisions.shared.applyPersistedValue(
                    encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey,
                    container: session.container, postNotification: true
                )
                return true
            }
        )
        let built = await waitForShelf(session.shelf)
        XCTAssertTrue(built, "ChapterShelf did not build")
        let realName = try XCTUnwrap(session.shelf.realChapterName(for: targetID))
        XCTAssertTrue(session.shelf.setPrivateChapterName("My Private Kyoto", forChapter: targetID))

        // 1. Partner's own text archive export uses alias (NQ2 A).
        let archive = PhoneMemoryArchiveBuilder.buildInput(shelf: session.shelf, actions: session.actions)
        XCTAssertEqual(archive.chapters.first(where: { $0.id == targetID })?.title, "My Private Kyoto")

        // 2. Partner's own Story Card export uses alias (NQ2 A).
        let chapter = try XCTUnwrap(session.shelf.chapter(id: targetID))
        let storyInput = ChapterReadPage.makeStoryCardInput(
            for: chapter, tripMemories: [], placeName: nil, myName: "Me", partnerName: "Lin"
        )
        XCTAssertEqual(storyInput.title, "My Private Kyoto")

        // 3. Partner's Share Extension chapter picker snapshot uses alias (NQ2 A).
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-alias-share-inbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let inbox = ShareExtensionInbox(rootURL: tempRoot)
        inbox.publishContextSnapshot(identity: .init(library: "test-library", share: "test-share"), chapters: session.shelf.cards, partnerDisplayName: "Lin")
        let published = try XCTUnwrap(inbox.queue.readContextSnapshot())
        XCTAssertEqual(published.chapters.first(where: { $0.id == targetID })?.name, "My Private Kyoto")

        // 4. WidgetSnapshotCoordinator uses alias for partner on received shared chapter, and real name for owner (NQ2 A).
        let widgetRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-alias-widget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: widgetRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: widgetRoot) }
        let suiteName = "moments-alias-widget-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed a fresh in-memory store with a single On This Day photo inside a shared trip.
        let widgetContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let wCtx = ModelContext(widgetContainer)
        let fixedNow = Date(timeIntervalSince1970: 1_765_880_000) // 2025-12-16
        let oneYearAgo = Calendar.current.date(byAdding: .year, value: -1, to: fixedNow)!
        let trip = Trip(id: "shared-trip-1", name: "Kyoto Real", startDate: oneYearAgo, endDate: oneYearAgo)
        wCtx.insert(trip)
        let photo = MediaItem(id: "photo-on-this-day", captureDate: oneYearAgo, kind: .photo, trip: trip)
        wCtx.insert(photo)
        let memory = Memory(id: "mem-1", text: "Warm tea by the river", author: .me, mediaItem: photo)
        wCtx.insert(memory)
        try wCtx.save()

        let partner = SharingController(phonePushOnly: true)
        partner.configureForPrivateChapterNameTests(container: widgetContainer, isOwner: false, syncedSharedTripIDs: [trip.id])
        let owner = SharingController(phonePushOnly: true)
        owner.configureForPrivateChapterNameTests(container: widgetContainer, isOwner: true, syncedSharedTripIDs: [trip.id])
        let previousCurrent = SharingController.current
        defer { SharingController.current = previousCurrent }
        XCTAssertTrue(partner.setPrivateChapterName("My Private Kyoto", for: trip.id, realName: trip.name))

        let writer = WidgetSnapshotWriter(containerURL: widgetRoot, defaults: defaults, defaultsSuiteName: suiteName, reloadTimelines: {})
        let coordinator = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: defaults, minimumInterval: 0,
            now: { fixedNow }, calendar: { .current }, thumbnailLoader: { _ in nil }
        )
        coordinator.configure(container: widgetContainer, triggerInitialRefresh: false)
        defer { coordinator.stop() }
        SharingController.current = partner
        let partnerWrote = await coordinator.refreshNow()
        XCTAssertTrue(partnerWrote)
        XCTAssertEqual(writer.readSnapshot()?.onThisDay.first?.placeTitle, "My Private Kyoto", "Partner widget snapshot must show her private alias")

        SharingController.current = owner
        let ownerWrote = await coordinator.refreshNow()
        XCTAssertTrue(ownerWrote)
        XCTAssertEqual(writer.readSnapshot()?.onThisDay.first?.placeTitle, "Kyoto Real", "Owner widget snapshot must always show real name")

        // 5. Re-verify realName was never corrupted in the store.
        let storedTrip = try XCTUnwrap(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == targetID }, in: ModelContext(session.container)))
        XCTAssertEqual(storedTrip.effectiveName, realName)
        XCTAssertEqual(SyncModelCoding.record(storedTrip).string("name"), realName)
    }
}
