import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Locks down the two high-risk sync query optimizations (Item 126 D5):
/// 1. `SwiftDataSyncStore.apply(_:)` and `applyDeletion(_:)` update
///    `SyncLibrarySnapshot` incrementally through `ModelContext.didSave` on
///    `save()` instead of forcing a full-library re-read on every remote edit.
/// 2. `SwiftDataSyncStore.performRemoteBatch(_:)` defers per-photo
///    `linkChildren` fetches and resolves waiting `Memory`, `MediaTag`,
///    `Favorite` and `PlaceOverride` rows once per batch via
///    `SyncModelApplier.linkChildren(ofMediaBatch:in:)`.
///
/// Synthetic data and in-memory stores only.
@MainActor
final class SyncIncrementalApplyAndBatchLinkTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let accounts = SyncAccountMap(currentAccountID: "acct-me", partnerAccountID: "acct-partner")
    private var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    // MARK: - Site 1: Incremental snapshot on remote apply / deletion

    func testRemoteApplyUpdatesSnapshotIncrementallyWithoutWholeRead() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // 1. Remote Memory insert + update
        var mem = SyncRecord(type: .memory, id: "mem-remote-1")
        mem.setReference("mediaID", "m1")
        mem.set("text", "Partner first words")
        mem.set("authorAccountID", "acct-partner")
        mem.set("createdAt", t0)
        mem.set("revision", 1)
        mem.set("updatedAt", t0.addingTimeInterval(10))
        mem.set("updatedBy", "acct-partner")
        store.apply(mem)
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Remote Memory insert should refresh incrementally")

        mem.set("text", "Partner edited words")
        mem.set("revision", 2)
        mem.set("updatedAt", t0.addingTimeInterval(20))
        store.apply(mem)
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Remote Memory update should refresh incrementally")

        // 2. Remote Comment, Favorite, Tag, MediaTag, PlaceOverride, MediaItem
        var comment = SyncRecord(type: .comment, id: "c-remote-1")
        comment.setReference("memoryID", "mem-remote-1")
        comment.set("text", "Nice photo")
        comment.set("authorAccountID", "acct-partner")
        comment.set("createdAt", t0)
        comment.set("updatedAt", t0.addingTimeInterval(30))
        store.apply(comment)

        var fav = SyncRecord(type: .favorite, id: "m1:acct-partner")
        fav.setReference("mediaID", "m1")
        fav.set("accountID", "acct-partner")
        fav.set("isFavorite", true)
        fav.set("changedAt", t0.addingTimeInterval(35))
        store.apply(fav)

        var media = SyncRecord(type: .mediaItem, id: "m-remote-1")
        media.set("captureDate", t0.addingTimeInterval(40))
        media.set("kindRaw", MediaKind.photo.rawValue)
        media.set("width", 4000)
        media.set("height", 3000)
        media.set("isScreenshot", false)
        media.setReference("tripID", "t1")
        media.setReference("placeID", "p-spot")
        media.set("ownerAccountID", "acct-partner")
        media.set("updatedAt", t0.addingTimeInterval(40))
        media.set("updatedBy", "acct-partner")
        store.apply(media)

        var person = SyncRecord(type: .person, id: "person-remote-1")
        person.set("name", "Alex")
        person.set("hidden", false)
        person.set("ownerAccountID", SyncAccountMap.localAlias)
        person.set("relation", "friend")
        person.set("createdAt", t0)
        person.set("updatedAt", t0.addingTimeInterval(50))
        store.apply(person)

        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Remote batch of edits + Person decision should refresh incrementally")
    }

    func testRemoteDeletionUpdatesSnapshotIncrementallyAndFallsBackForTripOrPlace() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)

        // Add a remote photo with a memory and revision so we test cascade delete too.
        var remotePhoto = SyncRecord(type: .mediaItem, id: "m-partner")
        remotePhoto.set("captureDate", t0)
        remotePhoto.set("kindRaw", MediaKind.photo.rawValue)
        remotePhoto.set("width", 2000)
        remotePhoto.set("height", 1500)
        remotePhoto.set("isScreenshot", false)
        remotePhoto.setReference("tripID", "t1")
        remotePhoto.set("ownerAccountID", "acct-partner")
        remotePhoto.set("updatedAt", t0)
        store.apply(remotePhoto)

        var remoteMem = SyncRecord(type: .memory, id: "mem-partner")
        remoteMem.setReference("mediaID", "m-partner")
        remoteMem.set("text", "On partner photo")
        remoteMem.set("authorAccountID", "acct-partner")
        remoteMem.set("createdAt", t0)
        remoteMem.set("revision", 1)
        remoteMem.set("updatedAt", t0)
        store.apply(remoteMem)

        var rev = SyncRecord(type: .memoryRevision, id: "rev-partner")
        rev.setReference("memoryID", "mem-partner")
        rev.set("text", "Earlier text")
        rev.set("editedAt", t0)
        rev.set("baseRevision", 1)
        store.apply(rev)
        try store.save()

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Delete a Comment incrementally
        _ = store.applyDeletion(SyncRecordKey(.comment, "c1"))
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Remote Comment deletion should not trigger whole read")

        // Delete a remote MediaItem (cascades Memory + MemoryRevision) incrementally
        let left = store.applyDeletion(SyncRecordKey(.mediaItem, "m-partner"))
        XCTAssertTrue(left.contains(SyncRecordKey(.mediaItem, "m-partner")))
        XCTAssertTrue(left.contains(SyncRecordKey(.memory, "mem-partner")))
        XCTAssertTrue(left.contains(SyncRecordKey(.memoryRevision, "rev-partner")))
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Remote MediaItem cascade deletion should refresh incrementally")

        // Deleting a Trip must still safely fall back to a whole read (deletionsReadWhole).
        _ = store.applyDeletion(SyncRecordKey(.trip, "t1"))
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 2, "Deleting a Trip must fall back to a whole read")
    }

    func testUnsavedRemoteApplyFallsBackToWholeReadSoSnapshotIsNeverStale() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)

        _ = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        var comment = SyncRecord(type: .comment, id: "c-unsaved")
        comment.setReference("memoryID", "mem1")
        comment.set("text", "Unsaved comment")
        comment.set("authorAccountID", "acct-partner")
        comment.set("createdAt", t0)
        comment.set("updatedAt", t0.addingTimeInterval(60))
        store.apply(comment)

        // Intentionally read BEFORE calling store.save(): must not return stale snapshot.
        let records = try store.allRecords()
        XCTAssertTrue(records.contains(where: { $0.key == SyncRecordKey(.comment, "c-unsaved") }))
        XCTAssertEqual(store.snapshot.wholeReads, 2, "Reading before save() must fall back to a whole read")
    }

    func testRemoteTripCoverDecisionEnvelopeUpdatesTripIncrementally() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        let payload = TripCoverChoice.encode(["t1": "m1"])
        let envelope = SyncModelCoding.syncedDecisionRecord(
            key: TripCoverChoice.defaultsKey,
            payload: payload,
            ownerAccountID: SyncAccountMap.localAlias,
            updatedAt: t0.addingTimeInterval(100)
        )
        store.apply(envelope)
        try store.save()

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Trip cover decision update should refresh Trip rows without a whole read")
    }

    // MARK: - Site 2: Batched linkChildren(ofMediaBatch:in:)

    func testPerformRemoteBatchLinksPreExistingOrphanChildrenAcrossAllFourTables() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        // Seed 12 sets of orphan children whose MediaItems have not arrived yet.
        let tag = Tag(id: "tg-orphan", displayName: "Sunset", updatedAt: t0)
        syncContext.insert(tag)
        for i in 0..<12 {
            let mediaID = "delayed-photo-\(i)"
            syncContext.insert(Memory(id: "om-\(i)", text: "Early memory \(i)", authorAccountID: "acct-partner", createdAt: t0, updatedAt: t0, mediaID: mediaID))
            syncContext.insert(MediaTag(id: "omt-\(i)", mediaID: mediaID, tagID: tag.id, updatedAt: t0, tag: tag))
            syncContext.insert(Favorite(id: "of-\(i)", mediaID: mediaID, accountID: "acct-partner", isFavorite: true, changedAt: t0))
            syncContext.insert(Moments.PlaceOverride(id: "opo-\(i)", mediaID: mediaID, accountID: "acct-partner", nameOverride: "Overlook \(i)", updatedAt: t0))
        }
        try syncContext.save()

        store.performRemoteBatch {
            for i in 0..<12 {
                store.apply(makePartnerMediaRecord(id: "delayed-photo-\(i)"))
            }
        }
        try store.save()

        let memories = try syncContext.fetch(FetchDescriptor<Memory>())
        let mediaTags = try syncContext.fetch(FetchDescriptor<MediaTag>())
        let favorites = try syncContext.fetch(FetchDescriptor<Favorite>())
        let overrides = try syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>())

        XCTAssertEqual(memories.count, 12)
        XCTAssertEqual(mediaTags.count, 12)
        XCTAssertEqual(favorites.count, 12)
        XCTAssertEqual(overrides.count, 12)

        for mem in memories { XCTAssertEqual(mem.mediaItem?.id, mem.mediaID) }
        for join in mediaTags { XCTAssertEqual(join.mediaItem?.id, join.mediaID) }
        for fav in favorites { XCTAssertEqual(fav.mediaItem?.id, fav.mediaID) }
        for ov in overrides { XCTAssertEqual(ov.mediaItem?.id, ov.mediaID) }
    }

    func testPerformRemoteBatchLinksOrphansArrivingEarlierInSameBatch() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        store.performRemoteBatch {
            var mem = SyncRecord(type: .memory, id: "same-batch-mem")
            mem.setReference("mediaID", "same-batch-photo")
            mem.set("text", "Arrived before photo in same batch")
            mem.set("authorAccountID", "acct-partner")
            mem.set("createdAt", t0)
            mem.set("revision", 1)
            mem.set("updatedAt", t0)
            store.apply(mem)

            var fav = SyncRecord(type: .favorite, id: "same-batch-fav")
            fav.setReference("mediaID", "same-batch-photo")
            fav.set("accountID", "acct-partner")
            fav.set("isFavorite", true)
            fav.set("changedAt", t0)
            store.apply(fav)

            store.apply(makePartnerMediaRecord(id: "same-batch-photo"))
        }
        try store.save()

        let mem = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "same-batch-mem" })).first)
        let fav = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.id == "same-batch-fav" })).first)
        XCTAssertEqual(mem.mediaItem?.id, "same-batch-photo")
        XCTAssertEqual(fav.mediaItem?.id, "same-batch-photo")
    }

    func testPerformRemoteBatchFlushesChildLinksBeforeSameBatchDeletionCascades() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        syncContext.insert(Memory(id: "cascade-orphan-mem", text: "Waiting memory", authorAccountID: "acct-partner", createdAt: t0, updatedAt: t0, mediaID: "m-del"))
        try syncContext.save()

        var left: Set<SyncRecordKey> = []
        store.performRemoteBatch {
            store.apply(makePartnerMediaRecord(id: "m-del"))
            left = store.applyDeletion(SyncRecordKey(.mediaItem, "m-del"))
        }
        try store.save()

        XCTAssertTrue(left.contains(SyncRecordKey(.mediaItem, "m-del")))
        XCTAssertTrue(left.contains(SyncRecordKey(.memory, "cascade-orphan-mem")),
                      "Deferred child links must flush before applyDeletion so cascade deletion sees waiting memories")
    }

    func testPerformRemoteBatchLinksOwnMemoriesBeforePromotingPreImportDraft() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        // Seed an unlinked own memory + a pre-import draft for the same cloud identifier.
        let cloudID = "icloud-asset-preimport-1"
        syncContext.insert(Memory(
            id: "own-orphan-mem",
            text: "Earlier own words",
            authorAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0,
            mediaID: "own-photo-1"
        ))
        let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: "own-photo-1")
        if let encodedMap = CrossDeviceSyncKeys.encodeStringMap(["own-photo-1": cloudID]),
           let data = LibraryDecisions.encode(encodedMap) {
            syncContext.insert(LocalDecision(key: shardKey, value: data, updatedAt: t0))
        }
        let draft = PreImportPhotoDraft(cloudIdentifier: cloudID, text: "Newer draft words", createdAt: t0, updatedAt: t0.addingTimeInterval(120))
        if let encodedDraft = draft.encoded(), let draftData = LibraryDecisions.encode(encodedDraft) {
            syncContext.insert(LocalDecision(
                key: CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID),
                value: draftData,
                updatedAt: draft.updatedAt
            ))
        }
        try syncContext.save()

        var ownMedia = makePartnerMediaRecord(id: "own-photo-1")
        ownMedia.set("ownerAccountID", SyncAccountMap.localAlias)
        store.performRemoteBatch {
            store.apply(ownMedia)
        }
        try store.save()

        let memories = try syncContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.count, 1, "Draft must merge into the existing unlinked memory instead of creating a duplicate")
        XCTAssertEqual(memories.first?.text, "Newer draft words")
        XCTAssertEqual(memories.first?.mediaItem?.id, "own-photo-1")
        let revisions = try syncContext.fetch(FetchDescriptor<MemoryRevision>())
        XCTAssertEqual(revisions.count, 1, "Replaced memory text must be preserved as a conflict revision")
        XCTAssertEqual(revisions.first?.text, "Earlier own words")
    }

    // MARK: - Helpers

    private func makeContexts() throws -> (ModelContext, ModelContext) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let syncContext = ModelContext(container)
        syncContext.autosaveEnabled = false
        return (container.mainContext, syncContext)
    }

    private func makeStore(_ syncContext: ModelContext) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: syncContext,
            accounts: accounts,
            orphans: SyncOrphanLinks(file: nil)
        )
    }

    private func seed(_ context: ModelContext) throws {
        let city = Place(id: "p-city", name: "Synthetic City", kind: .city, latitude: 0.01, longitude: 0.02, updatedAt: t0)
        let spot = Place(id: "p-spot", name: "Synthetic Spot", kind: .spot, latitude: 0.011, longitude: 0.021, parent: city, updatedAt: t0)
        let trip = Trip(id: "t1", name: "Synthetic trip", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        let item = MediaItem(
            id: "m1", captureDate: t0, latitude: 0.011, longitude: 0.021, width: 4000, height: 3000,
            title: "Synthetic photo", place: spot, trip: trip, updatedAt: t0, localDayKey: "2023-11-14"
        )
        let memory = Memory(id: "mem1", text: "Local memory", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: item)
        let comment = Comment(id: "c1", memoryID: "mem1", text: "Local comment", createdAt: t0, updatedAt: t0)
        let tag = Tag(id: "tg1", displayName: "Beach", updatedAt: t0)
        let join = MediaTag(id: "m1:tg1", updatedAt: t0, mediaItem: item, tag: tag)
        context.insert(city)
        context.insert(spot)
        context.insert(trip)
        context.insert(item)
        context.insert(memory)
        context.insert(comment)
        context.insert(tag)
        context.insert(join)
        try context.save()
    }

    private func makePartnerMediaRecord(id: String) -> SyncRecord {
        var r = SyncRecord(type: .mediaItem, id: id)
        r.set("captureDate", t0)
        r.set("kindRaw", MediaKind.photo.rawValue)
        r.set("width", 4000)
        r.set("height", 3000)
        r.set("isScreenshot", false)
        r.set("ownerAccountID", "acct-partner")
        r.set("updatedAt", t0)
        r.set("updatedBy", "acct-partner")
        return r
    }

    private func assertMatchesFreshWholeRead(
        _ store: SwiftDataSyncStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let kept = try store.allRecords()
        guard let container else { return XCTFail("no container", file: file, line: line) }
        let freshStore = SwiftDataSyncStore(
            context: ModelContext(container),
            accounts: accounts,
            orphans: store.orphans
        )
        let fresh = try freshStore.allRecords()
        XCTAssertEqual(kept.map(\.digest).sorted(), fresh.map(\.digest).sorted(), file: file, line: line)
        XCTAssertEqual(kept.count, fresh.count, file: file, line: line)
    }
}
