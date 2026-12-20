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

        // 2. Remote Comment, Favorite, Tag, MediaTag, PlaceOverride, MediaItem, Person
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

        var tag = SyncRecord(type: .tag, id: "tg-remote-1")
        tag.set("displayName", "Mountains")
        tag.set("normalizedName", "mountains")
        tag.set("updatedAt", t0.addingTimeInterval(36))
        tag.set("updatedBy", "acct-partner")
        store.apply(tag)

        var mediaTag = SyncRecord(type: .mediaTag, id: "m1:tg-remote-1")
        mediaTag.setReference("mediaID", "m1")
        mediaTag.setReference("tagID", "tg-remote-1")
        mediaTag.set("updatedAt", t0.addingTimeInterval(37))
        mediaTag.set("updatedBy", "acct-partner")
        store.apply(mediaTag)

        var placeOverride = SyncRecord(type: .placeOverride, id: "po-remote-1")
        placeOverride.setReference("mediaID", "m1")
        placeOverride.setReference("placeID", "p-spot")
        placeOverride.set("accountID", "acct-partner")
        placeOverride.set("nameOverride", "Partner Spot Name")
        placeOverride.set("updatedAt", t0.addingTimeInterval(38))
        placeOverride.set("updatedBy", "acct-partner")
        store.apply(placeOverride)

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

        // Intentionally read BEFORE calling store.save(): must not return stale snapshot
        // and must not cache temporary PersistentIdentifiers after save().
        let records = try store.allRecords()
        XCTAssertTrue(records.contains(where: { $0.key == SyncRecordKey(.comment, "c-unsaved") }))
        XCTAssertEqual(store.snapshot.wholeReads, 2, "Reading before save() must fall back to a whole read")

        let withoutPreviews = try store.allRecordsWithoutPreviews()
        XCTAssertTrue(withoutPreviews.contains(where: { $0.key == SyncRecordKey(.comment, "c-unsaved") }))
        XCTAssertEqual(store.snapshot.wholeReads, 3, "Dirty-context reads must not stay cached")

        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 4, "First clean read after dirty reads caches permanent IDs")

        // Delete the newly saved comment from mainContext: no ghost temporary ID may survive.
        let inserted = try XCTUnwrap(main.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-unsaved" })).first)
        let deletionChanges = try captureDidSave(main) { main.delete(inserted) }
        store.noteLocalChanges(deletionChanges)
        try assertMatchesFreshWholeRead(store)
        let afterDelete = try store.allRecords()
        XCTAssertFalse(afterDelete.contains(where: { $0.key == SyncRecordKey(.comment, "c-unsaved") }))
        XCTAssertEqual(store.snapshot.wholeReads, 4, "Subsequent deletion after clean reload refreshes incrementally")
    }

    func testSaveFailureLeavesDirtyContextThatRecoversWithoutGhostTemporaryID() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        var mem = SyncRecord(type: .memory, id: "mem-transient-fail")
        mem.setReference("mediaID", "m1")
        mem.set("text", "Saved on retry")
        mem.set("authorAccountID", "acct-partner")
        mem.set("createdAt", t0)
        mem.set("revision", 1)
        mem.set("updatedAt", t0.addingTimeInterval(70))
        mem.set("updatedBy", "acct-partner")
        store.apply(mem)

        let transientSaveError = NSError(domain: "SyncTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Simulated transient save failure"])
        store.injectSaveError = { transientSaveError }
        XCTAssertThrowsError(try store.save(), "Injected save error should fail save()")
        XCTAssertTrue(syncContext.hasChanges, "Failed save leaves dirty uncommitted row in context")

        // Next reconcile reads while context is still dirty: must see the row and NOT retain its temporary ID.
        let dirtyRecords = try store.allRecords()
        XCTAssertEqual(dirtyRecords.filter { $0.key == SyncRecordKey(.memory, "mem-transient-fail") }.count, 1)

        // Retry save() once transient error clears.
        store.injectSaveError = nil
        try store.save()

        let cleanRecords = try store.allRecords()
        XCTAssertEqual(cleanRecords.filter { $0.key == SyncRecordKey(.memory, "mem-transient-fail") }.count, 1,
                       "Permanent ID after retry save must not duplicate the earlier temporary ID")
        try assertMatchesFreshWholeRead(store)

        // Deleting the saved row must completely remove it (no permanent ghost temporary ID).
        let saved = try XCTUnwrap(main.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-transient-fail" })).first)
        let delChanges = try captureDidSave(main) { main.delete(saved) }
        store.noteLocalChanges(delChanges)
        let afterDelete = try store.allRecords()
        XCTAssertFalse(afterDelete.contains(where: { $0.key == SyncRecordKey(.memory, "mem-transient-fail") }))
        try assertMatchesFreshWholeRead(store)

        // Also verify apply() error invalidates snapshot, surfaces via takeApplyError(), and recovers cleanly.
        let wholeBeforeApplyError = store.snapshot.wholeReads
        let transientApplyError = NSError(domain: "SyncTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Simulated apply error"])
        store.injectApplyError = { transientApplyError }
        var comment = SyncRecord(type: .comment, id: "c-after-apply-err")
        comment.setReference("memoryID", "mem1")
        comment.set("text", "Applied after recovery")
        comment.set("authorAccountID", "acct-partner")
        comment.set("createdAt", t0)
        comment.set("updatedAt", t0.addingTimeInterval(80))
        store.apply(comment)
        XCTAssertNotNil(store.takeApplyError())
        XCTAssertNil(store.takeApplyError(), "takeApplyError() returns the error once")

        store.injectApplyError = nil
        store.apply(comment)
        try store.save()
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, wholeBeforeApplyError + 1,
                       "An apply() error must invalidate the snapshot so the next read rebuilds cleanly")
    }

    func testRemoteTripCoverDecisionEnvelopeUpdatesTripIncrementally() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // 1. Set manual cover choice
        let payload = TripCoverChoice.encode(["t1": "m1"])
        let envelope = SyncModelCoding.syncedDecisionRecord(
            key: TripCoverChoice.defaultsKey,
            payload: payload,
            ownerAccountID: SyncAccountMap.localAlias,
            updatedAt: t0.addingTimeInterval(100)
        )
        store.apply(envelope)
        try store.save()

        let afterCover = try store.allRecords()
        let tripAfterCover = try XCTUnwrap(afterCover.first(where: { $0.key == SyncRecordKey(.trip, "t1") }))
        let decodedCover = CrossDeviceCoverSync.decodeSplitField(tripAfterCover.string("splitOverrideDayKeys"))
        XCTAssertEqual(decodedCover.cover?.coverID, "m1")
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Trip cover decision update should refresh Trip rows without a whole read")

        // 2. Set custom cover focus
        let focusPayload = TripCoverFocusChoice.encode(["t1": ["m1": CoverFocus(x: 0.42, y: 0.25)]])
        let focusEnvelope = SyncModelCoding.syncedDecisionRecord(
            key: TripCoverFocusChoice.defaultsKey,
            payload: focusPayload,
            ownerAccountID: SyncAccountMap.localAlias,
            updatedAt: t0.addingTimeInterval(110)
        )
        store.apply(focusEnvelope)
        try store.save()

        let afterFocus = try store.allRecords()
        let tripAfterFocus = try XCTUnwrap(afterFocus.first(where: { $0.key == SyncRecordKey(.trip, "t1") }))
        let decodedFocus = CrossDeviceCoverSync.decodeSplitField(tripAfterFocus.string("splitOverrideDayKeys"))
        XCTAssertEqual(decodedFocus.cover?.coverID, "m1")
        let wireFocus = try XCTUnwrap(decodedFocus.cover?.focus?["m1"])
        XCTAssertEqual(wireFocus.x, 0.42, accuracy: 0.001)
        XCTAssertEqual(wireFocus.y, 0.25, accuracy: 0.001)
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Trip cover focus update should refresh Trip rows without a whole read")

        // 3. Clear cover choice
        let clearEnvelope = SyncModelCoding.syncedDecisionRecord(
            key: TripCoverChoice.defaultsKey,
            payload: TripCoverChoice.encode([:]),
            ownerAccountID: SyncAccountMap.localAlias,
            updatedAt: t0.addingTimeInterval(120)
        )
        store.apply(clearEnvelope)
        try store.save()

        let afterClear = try store.allRecords()
        let tripAfterClear = try XCTUnwrap(afterClear.first(where: { $0.key == SyncRecordKey(.trip, "t1") }))
        let decodedClear = CrossDeviceCoverSync.decodeSplitField(tripAfterClear.string("splitOverrideDayKeys"))
        XCTAssertNil(decodedClear.cover?.coverID)
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1, "Clearing trip cover should refresh Trip rows without a whole read")
    }

    func testPhoneResolveLocalChangesInterleavedWithRemoteWritesAndCoverUpdates() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let person = Person(id: "person-1", name: "Sam", createdAt: t0, updatedAt: t0, ownerAccountID: SyncAccountMap.localAlias)
        main.insert(person)
        try main.save()

        let store = makeStore(syncContext)

        // Seed two PeopleGroups + a Person relation so deleting grp-1 updates
        // LocalDecision in place (keeping snapshot.isLoaded == true) rather
        // than deleting the LocalDecision row.
        var group1 = SyncRecord(type: .peopleGroup, id: "grp-1")
        group1.set("name", "Family")
        group1.set("memberPersonIDs", OwnZonePeopleCodec.encodeMemberIDs(["person-1"]))
        group1.set("sortOrder", 0)
        group1.set("ownerAccountID", SyncAccountMap.localAlias)
        group1.set("updatedAt", t0)
        store.apply(group1)
        var group2 = SyncRecord(type: .peopleGroup, id: "grp-2")
        group2.set("name", "Friends")
        group2.set("memberPersonIDs", OwnZonePeopleCodec.encodeMemberIDs(["person-1"]))
        group2.set("sortOrder", 1)
        group2.set("ownerAccountID", SyncAccountMap.localAlias)
        group2.set("updatedAt", t0)
        store.apply(group2)
        var personRec = SyncRecord(type: .person, id: "person-1")
        personRec.set("name", "Sam")
        personRec.set("hidden", false)
        personRec.set("ownerAccountID", SyncAccountMap.localAlias)
        personRec.set("relation", "friend")
        personRec.set("createdAt", t0)
        personRec.set("updatedAt", t0)
        store.apply(personRec)
        try store.save()

        // Prime snapshot as iPhone's phoneCatchUp does.
        _ = try store.allRecordsWithoutPreviews()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Part A: Mac remotely deletes PeopleGroup("grp-1") and changes Person("person-1") relation.
        _ = store.applyDeletion(SyncRecordKey(.peopleGroup, "grp-1"))
        personRec.set("relation", PersonRelation.Kind.bestFriend.rawValue)
        personRec.set("updatedAt", t0.addingTimeInterval(30))
        store.apply(personRec)
        try store.save()

        // iPhone locally writes an unrelated LocalDecision (read activity IDs).
        let readChanges = try captureDidSave(main, spaces: [.shared, .own]) {
            let encoded = SyncedReadStateStore.encode(["act-1"])
            if let data = LibraryDecisions.encode(encoded) {
                main.insert(LocalDecision(key: CrossDeviceSyncKeys.recentReadActivityIDs, value: data, updatedAt: t0.addingTimeInterval(40)))
            }
        }
        let resolvedAfterRemoteDecision = try store.resolveLocalChanges(readChanges)
        XCTAssertFalse(resolvedAfterRemoteDecision.deleted.contains(SyncRecordKey(.peopleGroup, "grp-1")),
                       "Remote PeopleGroup deletion must not be attributed to local iPhone save")
        XCTAssertFalse(resolvedAfterRemoteDecision.saved.contains(SyncRecordKey(.person, "person-1")),
                       "Remote Person relation change must not be attributed to local iPhone save")
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Part B: Mac remotely inserts a Memory, then iPhone locally deletes it via didSave.
        var remoteMem = SyncRecord(type: .memory, id: "mem-remote-del")
        remoteMem.setReference("mediaID", "m1")
        remoteMem.set("text", "Will be deleted on phone")
        remoteMem.set("authorAccountID", SyncAccountMap.localAlias)
        remoteMem.set("createdAt", t0)
        remoteMem.set("revision", 1)
        remoteMem.set("updatedAt", t0.addingTimeInterval(50))
        store.apply(remoteMem)
        try store.save()

        let fetchedMem = try XCTUnwrap(main.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-remote-del" })).first)
        let localDeleteChanges = try captureDidSave(main, spaces: [.shared, .own]) {
            main.delete(fetchedMem)
        }
        let resolvedDelete = try store.resolveLocalChanges(localDeleteChanges)
        XCTAssertTrue(resolvedDelete.deleted.contains(SyncRecordKey(.memory, "mem-remote-del")),
                      "Local deletion of a recently fetched remote row must resolve its key")
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Part C: iPhone locally sets Trip cover + focus AND Person relation in LocalDecision,
        // resolves via resolveLocalChanges, and reads allRecordsWithoutPreviews(): rows[.trip]
        // and rows[.person] must be re-encoded immediately without a whole read.
        let coverChanges = try captureDidSave(main, spaces: [.shared, .own]) {
            if let coverData = LibraryDecisions.encode(TripCoverChoice.encode(["t1": "m1"])) {
                main.insert(LocalDecision(key: TripCoverChoice.defaultsKey, value: coverData, updatedAt: t0.addingTimeInterval(60)))
            }
            if let focusData = LibraryDecisions.encode(TripCoverFocusChoice.encode(["t1": ["m1": CoverFocus(x: 0.3, y: 0.7)]])) {
                main.insert(LocalDecision(key: TripCoverFocusChoice.defaultsKey, value: focusData, updatedAt: t0.addingTimeInterval(60)))
            }
            let relationsKey = PeopleDecisionKeys.relations
            if let relRow = try? main.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == relationsKey })).first,
               let relData = LibraryDecisions.encode(["person-1": "partner"]) {
                relRow.value = relData
                relRow.updatedAt = t0.addingTimeInterval(60)
            }
        }
        let resolvedCoverAndRelation = try store.resolveLocalChanges(coverChanges)
        XCTAssertTrue(resolvedCoverAndRelation.saved.contains(SyncRecordKey(.person, "person-1")))
        let afterCoverResolve = try store.allRecordsWithoutPreviews()
        let resolvedTrip = try XCTUnwrap(afterCoverResolve.first(where: { $0.key == SyncRecordKey(.trip, "t1") }))
        let decodedResolvedTrip = CrossDeviceCoverSync.decodeSplitField(resolvedTrip.string("splitOverrideDayKeys"))
        XCTAssertEqual(decodedResolvedTrip.cover?.coverID, "m1", "resolveKeys must re-encode rows[.trip] when cover decisions change")
        let resolvedFocus = try XCTUnwrap(decodedResolvedTrip.cover?.focus?["m1"])
        XCTAssertEqual(resolvedFocus.x, 0.3, accuracy: 0.001)
        XCTAssertEqual(resolvedFocus.y, 0.7, accuracy: 0.001)
        let resolvedPerson = try XCTUnwrap(afterCoverResolve.first(where: { $0.key == SyncRecordKey(.person, "person-1") }))
        XCTAssertEqual(resolvedPerson.string("relation"), "partner", "resolveKeys must re-encode rows[.person] when relation decisions change")
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(store)

        // Part D: Direct snapshot.resolveKeys flushes pending changes queued via snapshot.note(_:).
        let keptComment = Comment(id: "c-kept-pending", memoryID: "mem1", text: "Kept", createdAt: t0, updatedAt: t0)
        let keptInsert = try captureDidSave(main, spaces: [.shared, .own]) { main.insert(keptComment) }
        store.noteLocalChanges(keptInsert)
        let localComment = Comment(id: "c-local-resolve", memoryID: "mem1", text: "Local", createdAt: t0, updatedAt: t0)
        let localInsert = try captureDidSave(main, spaces: [.shared, .own]) { main.insert(localComment) }
        let resolvedWithPending = try store.snapshot.resolveKeys(for: localInsert, in: syncContext)
        XCTAssertEqual(resolvedWithPending.saved, [SyncRecordKey(.comment, "c-local-resolve")])
        let recordsAfterPendingFlush = try store.allRecordsWithoutPreviews()
        XCTAssertTrue(recordsAfterPendingFlush.contains(where: { $0.key == SyncRecordKey(.comment, "c-kept-pending") }))
        XCTAssertTrue(recordsAfterPendingFlush.contains(where: { $0.key == SyncRecordKey(.comment, "c-local-resolve") }))
    }

    func testOutOfOrderDebouncedLocalEditAfterRemotePlaceDeletionStillReadsWhole() throws {
        let (main, syncContext) = try makeContexts()
        try seed(main)
        let otherPlace = Place(id: "p-other", name: "Other Place", kind: .spot, latitude: 0.02, longitude: 0.03, updatedAt: t0)
        main.insert(otherPlace)
        try main.save()

        // Also unit-test SyncLocalChanges.merge: deleted stays deleted when an earlier save merges later.
        var mergedChanges = SyncLocalChanges(deleted: [otherPlace.persistentModelID])
        mergedChanges.merge(SyncLocalChanges(saved: [otherPlace.persistentModelID]))
        XCTAssertEqual(mergedChanges.deleted, [otherPlace.persistentModelID])
        XCTAssertTrue(mergedChanges.saved.isEmpty)

        let store = makeStore(syncContext)
        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // T1: mainContext locally edits p-spot and p-other, buffered in 2s debounce.
        let spot = try XCTUnwrap(main.fetch(FetchDescriptor<Place>(predicate: #Predicate { $0.id == "p-spot" })).first)
        let debouncedLocalEdit = try captureDidSave(main, spaces: [.shared, .own]) {
            spot.name = "Edited Spot"
            spot.updatedAt = t0.addingTimeInterval(10)
            otherPlace.name = "Edited Other"
            otherPlace.updatedAt = t0.addingTimeInterval(10)
        }

        // T2: Remote deletion of p-spot arrives and saves immediately (SwiftData clears m1.place).
        // Make m1 a partner photo so applyDeletion actually removes p-spot (not protected by local original).
        let m1 = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m1" })).first)
        m1.sourceRaw = SyncModelCoding.sharedSourceRaw
        m1.ownerAccountID = "acct-partner"
        try syncContext.save()
        store.snapshot.invalidate()
        try assertMatchesFreshWholeRead(store)
        let wholeReadsBeforeDelete = store.snapshot.wholeReads

        let deletedKeys = store.applyDeletion(SyncRecordKey(.place, "p-spot"))
        XCTAssertEqual(deletedKeys, [SyncRecordKey(.place, "p-spot")])
        try store.save()

        // T3: Debounce fires and hands earlier T1 save [p-spot, p-other] to noteLocalChanges.
        store.noteLocalChanges(debouncedLocalEdit)

        let records = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, wholeReadsBeforeDelete + 1,
                       "Out-of-order debounced edit after Place deletion must not mask deletionsReadWhole")
        let mediaAfter = try XCTUnwrap(records.first(where: { $0.key == SyncRecordKey(.mediaItem, "m1") }))
        XCTAssertNil(mediaAfter.string("placeID"), "Photo whose place was deleted must have placeID cleared in snapshot")
        try assertMatchesFreshWholeRead(store)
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

    private func applyBatch(_ records: [SyncRecord], to store: SwiftDataSyncStore) {
        store.performRemoteBatch(records: records) {
            for record in records { store.apply(record) }
        }
    }

    func testBatchDuplicateMediaAndTripsLinkInEitherOrder() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        var child = SyncRecord(type: .memory, id: "child")
        child.setReference("mediaID", "first")
        child.set("text", "before photo")
        var photo = makePartnerMediaRecord(id: "first")
        photo.setReference("tripID", "trip")
        var trip = SyncRecord(type: .trip, id: "trip")
        trip.set("name", "Initial")
        var duplicate = photo
        duplicate.set("width", 1234)
        var renamed = trip
        renamed.set("name", "Renamed")
        var second = makePartnerMediaRecord(id: "second")
        second.setReference("tripID", "trip")
        applyBatch([child, photo, duplicate, trip, second, renamed], to: store)
        try store.save()
        XCTAssertNil(store.takeApplyError())
        let photos = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(photos.count, 2)
        XCTAssertEqual(photos.first { $0.id == "first" }?.width, 1234)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Trip>()), 1)
        XCTAssertTrue(photos.allSatisfy { $0.trip?.name == "Renamed" })
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).first?.mediaItem?.id, "first")
    }

    func testBatchTripArrivesAfterPhotoWasSaved() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        var photo = makePartnerMediaRecord(id: "early")
        photo.setReference("tripID", "late")
        applyBatch([photo], to: store)
        try store.save()
        let early = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(early.tripID, "late")
        XCTAssertNil(early.trip)
        applyBatch([SyncRecord(type: .trip, id: "late")], to: store)
        try store.save()
        XCTAssertEqual(early.trip?.id, "late")
        XCTAssertNil(store.takeApplyError())
    }

    func testBatchMixedDeletionAndOwnPartnerMediaKeepOwnershipRules() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        let own = MediaItem(id: "own", source: .photos)
        own.photosLocalIdentifier = "synthetic-own"
        context.insert(own)
        try context.save()
        var echo = makePartnerMediaRecord(id: "own")
        echo.set("ownerAccountID", SyncAccountMap.localAlias)
        let removed = makePartnerMediaRecord(id: "removed")
        let partner = makePartnerMediaRecord(id: "partner")
        let records = [echo, removed, partner]
        store.performRemoteBatch(records: records) {
            store.apply(records[0])
            store.apply(records[1])
            XCTAssertTrue(store.applyDeletion(echo.key).isEmpty)
            XCTAssertEqual(store.applyDeletion(removed.key), [removed.key])
            store.apply(records[1])
            store.apply(records[2])
        }
        try store.save()
        let photos = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(Set(photos.map(\.id)), ["own", "partner", "removed"])
        XCTAssertEqual(photos.first { $0.id == "partner" }?.ownerAccountID, "acct-partner")
        XCTAssertEqual(own.photosLocalIdentifier, "synthetic-own")
        XCTAssertNil(own.ownerAccountID)
        XCTAssertNil(store.takeApplyError())
    }

    func testBatchRollbackAfterMidApplyErrorReusesIDsInNextBatch() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        var photo = makePartnerMediaRecord(id: "retry")
        photo.setReference("tripID", "retry-trip")
        let trip = SyncRecord(type: .trip, id: "retry-trip")
        var calls = 0
        store.injectApplyError = {
            calls += 1
            return calls == 3 ? NSError(domain: "Synthetic", code: 1) : nil
        }
        applyBatch([trip, photo, makePartnerMediaRecord(id: "failed")], to: store)
        store.injectApplyError = nil
        XCTAssertNotNil(store.takeApplyError())
        context.rollback()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MediaItem>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Trip>()), 0)
        applyBatch([photo, trip], to: store)
        try store.save()
        XCTAssertNil(store.takeApplyError())
        let photos = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(photos.map(\.id), ["retry"])
        XCTAssertEqual(photos.first?.trip?.id, "retry-trip")
    }

    func testDuplicateStoredIDsUseExactLegacyLookup() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        let partner = MediaItem(id: "duplicate-id", width: 100, height: 100, source: .file, updatedAt: t0)
        partner.ownerAccountID = "acct-partner"
        let deletedPartner = MediaItem(id: "duplicate-id", width: 200, height: 200, source: .file, updatedAt: t0.addingTimeInterval(1))
        deletedPartner.sourceRaw = SyncModelCoding.sharedSourceRaw
        deletedPartner.ownerAccountID = "acct-partner"
        deletedPartner.deletedAt = t0
        let own = MediaItem(id: "duplicate-id", width: 300, height: 300, source: .photos, updatedAt: t0.addingTimeInterval(2))
        own.photosLocalIdentifier = "synthetic-own-duplicate"
        let olderTrip = Trip(id: "duplicate-trip", name: "Older", updatedAt: t0)
        let newerTrip = Trip(id: "duplicate-trip", name: "Newer", updatedAt: t0.addingTimeInterval(1))
        for row in [partner, deletedPartner, own] { context.insert(row) }
        context.insert(olderTrip)
        context.insert(newerTrip)
        try context.save()

        let legacyMediaLookup = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "duplicate-id" }, in: context))
        let legacyTripLookup = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "duplicate-trip" }, in: context))

        var incomingMedia = makePartnerMediaRecord(id: "duplicate-id")
        incomingMedia.set("width", 999)
        incomingMedia.set("ownerAccountID", "acct-partner")
        var incomingTrip = SyncRecord(type: .trip, id: "duplicate-trip")
        incomingTrip.set("name", "Server trip")
        incomingTrip.set("updatedAt", t0.addingTimeInterval(10))
        store.performRemoteBatch {
            store.apply(incomingMedia)
            store.apply(incomingTrip)
        }
        try store.save()

        let mediaRows = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "duplicate-id" }))
        let changedMedia = try XCTUnwrap(mediaRows.first { $0.width == 999 })
        XCTAssertEqual(mediaRows.filter { $0.width == 999 }.count, 1)
        XCTAssertTrue(changedMedia === legacyMediaLookup, "The change follows the exact per-record fetchLimit lookup")
        let tripRows = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "duplicate-trip" }))
        let changedTrip = try XCTUnwrap(tripRows.first { $0.name == "Server trip" })
        XCTAssertEqual(tripRows.filter { $0.name == "Server trip" }.count, 1)
        XCTAssertTrue(changedTrip === legacyTripLookup, "Duplicate trips follow the exact per-record lookup too")
    }

    func testBatchLookupIndexResolvesDuplicateStoredIDsWithoutTrapping() throws {
        let (_, context) = try makeContexts()
        let store = makeStore(context)
        let partner = MediaItem(id: "indexed-duplicate", width: 100, height: 100, source: .file, updatedAt: t0)
        partner.ownerAccountID = "acct-partner"
        let deletedPartner = MediaItem(id: "indexed-duplicate", width: 200, height: 200, source: .file, updatedAt: t0.addingTimeInterval(1))
        deletedPartner.ownerAccountID = "acct-partner"
        deletedPartner.deletedAt = t0
        let own = MediaItem(id: "indexed-duplicate", width: 300, height: 300, source: .photos, updatedAt: t0.addingTimeInterval(2))
        own.photosLocalIdentifier = "synthetic-indexed-own"
        let olderTrip = Trip(id: "indexed-trip", name: "Older", updatedAt: t0)
        let newerTrip = Trip(id: "indexed-trip", name: "Newer", updatedAt: t0.addingTimeInterval(1))
        for row in [partner, deletedPartner, own] { context.insert(row) }
        context.insert(olderTrip)
        context.insert(newerTrip)
        try context.save()

        let legacyMediaLookup = try XCTUnwrap(SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "indexed-duplicate" }, in: context))
        let legacyTripLookup = try XCTUnwrap(SyncModelCoding.find(Trip.self, #Predicate { $0.id == "indexed-trip" }, in: context))

        var media = makePartnerMediaRecord(id: "indexed-duplicate")
        media.set("width", 999)
        media.set("ownerAccountID", "acct-partner")
        var trip = SyncRecord(type: .trip, id: "indexed-trip")
        trip.set("name", "Server trip")
        trip.set("updatedAt", t0.addingTimeInterval(10))
        store.performRemoteBatch(records: [media, trip]) {
            store.apply(media)
            store.apply(trip)
        }
        try store.save()

        XCTAssertNil(store.takeApplyError())
        let mediaRows = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "indexed-duplicate" }))
        let changedMedia = try XCTUnwrap(mediaRows.first { $0.width == 999 })
        XCTAssertEqual(mediaRows.filter { $0.width == 999 }.count, 1, "No more than one duplicate row changes")
        XCTAssertTrue(changedMedia === legacyMediaLookup, "Indexed duplicate handling uses the same original lookup")
        let tripRows = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "indexed-trip" }))
        let changedTrip = try XCTUnwrap(tripRows.first { $0.name == "Server trip" })
        XCTAssertEqual(tripRows.filter { $0.name == "Server trip" }.count, 1)
        XCTAssertTrue(changedTrip === legacyTripLookup, "Indexed duplicate trip handling uses the same original lookup")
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

    func testPerformRemoteBatchLinksOrphanMemoryWhenMediaArrivesBeforeShardOrDraft() throws {
        // Case A: orphan Memory + shard exist; in same batch MediaItem arrives BEFORE recentDraft.
        do {
            let (_, syncContext) = try makeContexts()
            let store = makeStore(syncContext)
            let cloudID = "icloud-asset-order-a"
            syncContext.insert(Memory(
                id: "own-orphan-a",
                text: "Existing own memory A",
                authorAccountID: SyncAccountMap.localAlias,
                createdAt: t0,
                updatedAt: t0,
                mediaID: "own-photo-a"
            ))
            let shardKey = CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: "own-photo-a")
            if let encodedMap = CrossDeviceSyncKeys.encodeStringMap(["own-photo-a": cloudID]),
               let data = LibraryDecisions.encode(encodedMap) {
                syncContext.insert(LocalDecision(key: shardKey, value: data, updatedAt: t0))
            }
            try syncContext.save()

            var ownMedia = makePartnerMediaRecord(id: "own-photo-a")
            ownMedia.set("ownerAccountID", SyncAccountMap.localAlias)
            let draft = PreImportPhotoDraft(cloudIdentifier: cloudID, text: "Draft A", createdAt: t0, updatedAt: t0.addingTimeInterval(120))
            let draftPayload = try XCTUnwrap(draft.encoded())
            let draftEnvelope = SyncModelCoding.syncedDecisionRecord(
                key: CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID),
                payload: draftPayload,
                ownerAccountID: SyncAccountMap.localAlias,
                updatedAt: draft.updatedAt
            )

            store.performRemoteBatch {
                store.apply(ownMedia)
                store.apply(draftEnvelope)
            }
            try store.save()

            let memories = try syncContext.fetch(FetchDescriptor<Memory>())
            XCTAssertEqual(memories.count, 1, "MediaItem before recentDraft in same batch must not duplicate Memory")
            XCTAssertEqual(memories.first?.text, "Draft A")
            XCTAssertEqual(memories.first?.mediaItem?.id, "own-photo-a")
            let revisions = try syncContext.fetch(FetchDescriptor<MemoryRevision>())
            XCTAssertEqual(revisions.count, 1)
            XCTAssertEqual(revisions.first?.text, "Existing own memory A")
        }

        // Case B: in same batch orphan Memory arrives first, MediaItem second, recentDraft third, photosCloudIDShard fourth.
        do {
            let (_, syncContext) = try makeContexts()
            let store = makeStore(syncContext)
            let cloudID = "icloud-asset-order-b"

            var orphanMem = SyncRecord(type: .memory, id: "own-orphan-b")
            orphanMem.setReference("mediaID", "own-photo-b")
            orphanMem.set("text", "Existing own memory B")
            orphanMem.set("authorAccountID", SyncAccountMap.localAlias)
            orphanMem.set("createdAt", t0)
            orphanMem.set("revision", 1)
            orphanMem.set("updatedAt", t0)

            var ownMedia = makePartnerMediaRecord(id: "own-photo-b")
            ownMedia.set("ownerAccountID", SyncAccountMap.localAlias)

            let draft = PreImportPhotoDraft(cloudIdentifier: cloudID, text: "Draft B", createdAt: t0, updatedAt: t0.addingTimeInterval(120))
            let draftPayload = try XCTUnwrap(draft.encoded())
            let draftEnvelope = SyncModelCoding.syncedDecisionRecord(
                key: CrossDeviceSyncKeys.recentDraftKey(cloudIdentifier: cloudID),
                payload: draftPayload,
                ownerAccountID: SyncAccountMap.localAlias,
                updatedAt: draft.updatedAt
            )

            let shardPayload = try XCTUnwrap(CrossDeviceSyncKeys.encodeStringMap(["own-photo-b": cloudID]))
            let shardEnvelope = SyncModelCoding.syncedDecisionRecord(
                key: CrossDeviceSyncKeys.photosCloudIDShardKey(forMediaID: "own-photo-b"),
                payload: shardPayload,
                ownerAccountID: SyncAccountMap.localAlias,
                updatedAt: t0.addingTimeInterval(60)
            )

            store.performRemoteBatch {
                store.apply(orphanMem)
                store.apply(ownMedia)
                store.apply(draftEnvelope)
                store.apply(shardEnvelope)
            }
            try store.save()

            let memories = try syncContext.fetch(FetchDescriptor<Memory>())
            XCTAssertEqual(memories.count, 1, "MediaItem before photosCloudIDShard in same batch must not duplicate Memory")
            XCTAssertEqual(memories.first?.text, "Draft B")
            XCTAssertEqual(memories.first?.mediaItem?.id, "own-photo-b")
            let revisions = try syncContext.fetch(FetchDescriptor<MemoryRevision>())
            XCTAssertEqual(revisions.count, 1)
            XCTAssertEqual(revisions.first?.text, "Existing own memory B")
        }
    }

    func testPerformRemoteBatchCrossesChunkBoundaryOver400PhotosAndLinksChildren() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        let total = 450
        let tag = Tag(id: "tg-chunk", displayName: "Chunked", updatedAt: t0)
        syncContext.insert(tag)
        let extraIndices: Set<Int> = [0, 399, 400, total - 1]
        for i in 0..<total {
            let mediaID = "chunk-photo-\(i)"
            syncContext.insert(Memory(id: "cm-\(i)", text: "Chunk memory \(i)", authorAccountID: "acct-partner", createdAt: t0, updatedAt: t0, mediaID: mediaID))
            if extraIndices.contains(i) {
                syncContext.insert(MediaTag(id: "cmt-\(i)", mediaID: mediaID, tagID: tag.id, updatedAt: t0, tag: tag))
                syncContext.insert(Favorite(id: "cf-\(i)", mediaID: mediaID, accountID: "acct-partner", isFavorite: true, changedAt: t0))
                syncContext.insert(Moments.PlaceOverride(id: "cpo-\(i)", mediaID: mediaID, accountID: "acct-partner", nameOverride: "Spot \(i)", updatedAt: t0))
            }
        }
        try syncContext.save()

        store.performRemoteBatch {
            for i in 0..<total {
                store.apply(makePartnerMediaRecord(id: "chunk-photo-\(i)"))
            }
        }
        try store.save()

        let memories = try syncContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.count, total)
        XCTAssertTrue(memories.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        let mediaTags = try syncContext.fetch(FetchDescriptor<MediaTag>())
        XCTAssertEqual(mediaTags.count, extraIndices.count)
        XCTAssertTrue(mediaTags.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        let favorites = try syncContext.fetch(FetchDescriptor<Favorite>())
        XCTAssertEqual(favorites.count, extraIndices.count)
        XCTAssertTrue(favorites.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        let overrides = try syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>())
        XCTAssertEqual(overrides.count, extraIndices.count)
        XCTAssertTrue(overrides.allSatisfy { $0.mediaItem?.id == $0.mediaID })
    }

    func testNestedPerformRemoteBatchAndMediaBeforeChildInSameBatch() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        syncContext.insert(Memory(id: "nested-orphan-inner", text: "Waiting for inner", authorAccountID: "acct-partner", createdAt: t0, updatedAt: t0, mediaID: "m-inner"))
        try syncContext.save()

        var linkedBeforeOuterEnds = false
        store.performRemoteBatch {
            store.apply(makePartnerMediaRecord(id: "m-outer"))
            store.performRemoteBatch {
                store.apply(makePartnerMediaRecord(id: "m-inner"))
                // Media arrives before its child in the same batch: child links directly.
                var childMem = SyncRecord(type: .memory, id: "nested-child-outer")
                childMem.setReference("mediaID", "m-outer")
                childMem.set("text", "Arrived after m-outer")
                childMem.set("authorAccountID", "acct-partner")
                childMem.set("createdAt", t0)
                childMem.set("revision", 1)
                childMem.set("updatedAt", t0)
                store.apply(childMem)
            }
            // Inner batch must NOT flush prematurely while outer batch is still open.
            let innerMem = try? syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "nested-orphan-inner" })).first
            linkedBeforeOuterEnds = (innerMem?.mediaItem != nil)
        }
        try store.save()

        XCTAssertFalse(linkedBeforeOuterEnds, "Nested performRemoteBatch must defer flushing until the outermost batch exits")
        let innerMem = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "nested-orphan-inner" })).first)
        let outerMem = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "nested-child-outer" })).first)
        XCTAssertEqual(innerMem.mediaItem?.id, "m-inner")
        XCTAssertEqual(outerMem.mediaItem?.id, "m-outer")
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

    private func captureDidSave(
        _ context: ModelContext,
        spaces: Set<SyncSpace> = [.shared, .own],
        _ mutate: () -> Void
    ) throws -> SyncLocalChanges {
        final class Box: @unchecked Sendable {
            var changes = SyncLocalChanges()
        }
        let box = Box()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { note in
            box.changes.merge(SyncSaveFilter.changes(in: note.userInfo, spaces: spaces))
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        mutate()
        try context.save()
        return box.changes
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
