import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Boundary-case unit tests for PR #592 (incremental `SyncLibrarySnapshot`
/// refresh on remote writes and batched `SyncModelApplier.linkChildren`):
/// 1. Incremental snapshot: exact single-row re-read (`rowsReread == 1`) on
///    single-record update/insert, zero re-reads on single-record delete,
///    consecutive edits (serial & coalesced), and revert (A -> B -> A).
/// 2. Out-of-order cross-batch arrival (children before parents across saves),
///    late local debounced edit after newer remote edit, delete-before-insert,
///    and duplicate remote record / deletion delivery (idempotency).
/// 3. Batch link: empty batch, 3,000-photo batch (crossing 8 `ChunkedFetch`
///    chunks), partially linked children + unrelated orphan isolation, and
///    mid-batch apply / `flushDeferredMediaLinks` / `save()` failure + retry.
/// 4. Joining a share when the local library already holds the same photo
///    (dedup on join & clean merge when adding the local photo to the shared trip).
/// 5. Offline backlog persisted across `SyncStateStore` relaunch and caught up
///    in one pass through `SwiftDataSyncStore` + `performRemoteBatch` without
///    triggering redundant whole-table reads.
///
/// Synthetic data and in-memory stores only.
@MainActor
final class SyncSnapshotAndBatchLinkEdgeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private var containers: [ModelContainer] = []
    private var tempFolders: [URL] = []

    override func tearDown() {
        containers.removeAll()
        for folder in tempFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempFolders.removeAll()
        super.tearDown()
    }

    // MARK: - 1. Incremental snapshot: single-row refresh, insert/delete, consecutive edits, revert

    func testIncrementalSnapshotRefreshesOnlyTheSingleTouchedRowOnUpdateInsertAndDelete() throws {
        let (main, syncContext) = try makeContexts()
        try seedMultiRowLibrary(main, count: 20)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 0)

        // 1. Update ONE Comment out of 20 -> exactly 1 row re-read, 0 extra whole reads.
        var editedComment = makeCommentRecord(id: "c-5", memoryID: "mem-5", text: "Updated comment 5", at: t0.addingTimeInterval(10))
        store.apply(editedComment)
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 1, "updating 1 Comment out of 60+ rows must re-read exactly 1 row")
        try assertMatchesFreshWholeRead(store)

        // 2. Update ONE Memory's text (relationship unchanged) -> exactly 1 more row re-read.
        let editedMemory = makeMemoryRecord(id: "mem-7", mediaID: "m-7", text: "Updated memory 7", author: ownerAccount, at: t0.addingTimeInterval(20))
        store.apply(editedMemory)
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 2, "updating 1 Memory text must re-read exactly 1 row")
        try assertMatchesFreshWholeRead(store)

        // 3. Insert ONE new Comment -> exactly 1 more row re-read.
        let insertedComment = makeCommentRecord(id: "c-brand-new", memoryID: "mem-0", text: "Brand new comment", at: t0.addingTimeInterval(30))
        store.apply(insertedComment)
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 3, "inserting 1 Comment must re-read exactly 1 row")
        let afterInsert = try store.allRecords()
        XCTAssertTrue(afterInsert.contains(where: { $0.key == SyncRecordKey(.comment, "c-brand-new") }))
        try assertMatchesFreshWholeRead(store)

        // 4. Delete that ONE Comment -> 0 rows re-read (removed directly from cached rows), 0 whole reads.
        let left = store.applyDeletion(SyncRecordKey(.comment, "c-brand-new"))
        XCTAssertEqual(left, [SyncRecordKey(.comment, "c-brand-new")])
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 3, "deleting 1 Comment must remove it from cache without re-reading rows")
        let afterDelete = try store.allRecords()
        XCTAssertFalse(afterDelete.contains(where: { $0.key == SyncRecordKey(.comment, "c-brand-new") }))
        try assertMatchesFreshWholeRead(store)

        // 5. Local edit of ONE Comment on mainContext via noteLocalChanges -> exactly 1 more row re-read.
        let targetComment = try XCTUnwrap(main.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-12" })).first)
        let localChanges = try captureDidSave(main) {
            targetComment.text = "Edited locally on mainContext"
            targetComment.updatedAt = t0.addingTimeInterval(40)
        }
        store.noteLocalChanges(localChanges)
        let afterLocalEdit = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 4, "a single local Comment edit must re-read exactly 1 row")
        XCTAssertEqual(
            afterLocalEdit.first(where: { $0.key == SyncRecordKey(.comment, "c-12") })?.string("text"),
            "Edited locally on mainContext"
        )
        try assertMatchesFreshWholeRead(store)

        // Keep mutated variable reference clean.
        editedComment.set("text", "noop")
    }

    func testIncrementalSnapshotHandlesConsecutiveEditsAndRevertToOriginalState() throws {
        let (main, syncContext) = try makeContexts()
        try seedMultiRowLibrary(main, count: 5)
        let store = makeStore(syncContext)

        let baselineRecords = try store.allRecords()
        let baselineComment = try XCTUnwrap(baselineRecords.first(where: { $0.key == SyncRecordKey(.comment, "c-1") }))
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 0)

        // A. Same record edited twice across two separate remote saves.
        store.apply(makeCommentRecord(id: "c-1", memoryID: "mem-1", text: "Edit v1", at: t0.addingTimeInterval(10)))
        try store.save()
        XCTAssertEqual(store.snapshot.rowsReread, 1)

        store.apply(makeCommentRecord(id: "c-1", memoryID: "mem-1", text: "Edit v2", at: t0.addingTimeInterval(20)))
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 2)
        let afterTwoSaves = try store.allRecords()
        XCTAssertEqual(afterTwoSaves.first(where: { $0.key == SyncRecordKey(.comment, "c-1") })?.string("text"), "Edit v2")
        try assertMatchesFreshWholeRead(store)

        // B. Same record applied twice BEFORE a single save() -> coalesced into 1 re-read.
        store.apply(makeCommentRecord(id: "c-1", memoryID: "mem-1", text: "Edit v3", at: t0.addingTimeInterval(30)))
        store.apply(makeCommentRecord(id: "c-1", memoryID: "mem-1", text: "Edit v4", at: t0.addingTimeInterval(40)))
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 3, "two applies to the same record before save() must re-read once")
        let afterCoalescedApply = try store.allRecords()
        XCTAssertEqual(afterCoalescedApply.first(where: { $0.key == SyncRecordKey(.comment, "c-1") })?.string("text"), "Edit v4")
        try assertMatchesFreshWholeRead(store)

        // C. Two local saves noted BEFORE one read() -> SyncLocalChanges.merge deduplicates PersistentIdentifier.
        let localRow = try XCTUnwrap(main.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-1" })).first)
        let saveA = try captureDidSave(main) {
            localRow.text = "Local v5"
            localRow.updatedAt = t0.addingTimeInterval(50)
        }
        let saveB = try captureDidSave(main) {
            localRow.text = "Local v6"
            localRow.updatedAt = t0.addingTimeInterval(60)
        }
        store.noteLocalChanges(saveA)
        store.noteLocalChanges(saveB)
        let afterCoalescedLocal = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 4, "two local saves on the same row before read() must coalesce into 1 re-read")
        XCTAssertEqual(afterCoalescedLocal.first(where: { $0.key == SyncRecordKey(.comment, "c-1") })?.string("text"), "Local v6")
        try assertMatchesFreshWholeRead(store)

        // D. Revert back to the exact original state (A -> B -> A): digest matches baseline verbatim.
        store.apply(baselineComment)
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 5)
        let afterRevert = try store.allRecords()
        let revertedComment = try XCTUnwrap(afterRevert.first(where: { $0.key == SyncRecordKey(.comment, "c-1") }))
        XCTAssertEqual(revertedComment.digest, baselineComment.digest, "reverting to original fields and timestamp must restore exact baseline digest")
        try assertMatchesFreshWholeRead(store)

        // E. Local edit A -> B -> A before SyncCoordinator.reconcile queues zero uploads.
        let stateFolder = makeTempFolder("revert-reconcile")
        let coordinator = SyncCoordinator(
            accounts: store.accounts,
            state: try SyncStateStore(folder: stateFolder),
            database: .privateDatabase,
            local: store
        )
        let server = InMemorySyncServer()
        let driver = InMemorySyncDriver(coordinator: coordinator, server: server)
        let allNow = try store.allRecords()
        coordinator.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: allNow))
        driver.send()
        XCTAssertTrue(coordinator.pending.isEmpty)

        let rowForRevert = try XCTUnwrap(main.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-2" })).first)
        let originalText = rowForRevert.text
        let originalStamp = rowForRevert.updatedAt
        let editForward = try captureDidSave(main) {
            rowForRevert.text = "Transient change"
            rowForRevert.updatedAt = t0.addingTimeInterval(99)
        }
        let editBack = try captureDidSave(main) {
            rowForRevert.text = originalText
            rowForRevert.updatedAt = originalStamp
        }
        store.noteLocalChanges(editForward)
        store.noteLocalChanges(editBack)
        coordinator.reconcile(localRecords: try store.allRecords())
        XCTAssertTrue(coordinator.pending.isEmpty, "local A -> B -> A revert before reconcile must not queue any save")
        XCTAssertEqual(store.snapshot.wholeReads, 1)
    }

    // MARK: - 2. Out-of-order arrival and duplicate arrival (idempotency)

    func testOutOfOrderCrossBatchArrivalLinksAllRelationshipsAndKeepsSnapshotConsistent() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        // Prime snapshot on empty store.
        XCTAssertTrue(try store.allRecords().isEmpty)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Batch 1: children arrive first across separate tables, plus child Place before parent Place.
        store.performRemoteBatch {
            store.apply(makeCommentRecord(id: "c-oo", memoryID: "mem-oo", text: "Early comment", at: t0))

            var rev = SyncRecord(type: .memoryRevision, id: "rev-oo")
            rev.setReference("memoryID", "mem-oo")
            rev.set("text", "Earlier text")
            rev.set("editedAt", t0)
            rev.set("baseRevision", 1)
            store.apply(rev)

            store.apply(makeMemoryRecord(id: "mem-oo", mediaID: "m-oo", text: "Early memory", author: partnerAccount, at: t0))

            var mediaTag = SyncRecord(type: .mediaTag, id: "m-oo:tg-oo")
            mediaTag.setReference("mediaID", "m-oo")
            mediaTag.setReference("tagID", "tg-oo")
            mediaTag.set("updatedAt", t0)
            store.apply(mediaTag)

            var fav = SyncRecord(type: .favorite, id: "m-oo:\(partnerAccount)")
            fav.setReference("mediaID", "m-oo")
            fav.set("accountID", partnerAccount)
            fav.set("isFavorite", true)
            fav.set("changedAt", t0)
            store.apply(fav)

            var po = SyncRecord(type: .placeOverride, id: "po-oo")
            po.setReference("mediaID", "m-oo")
            po.setReference("placeID", "p-spot-oo")
            po.set("accountID", partnerAccount)
            po.set("nameOverride", "Lookout")
            po.set("updatedAt", t0)
            store.apply(po)

            var spot = SyncRecord(type: .place, id: "p-spot-oo")
            spot.set("name", "Cliff Spot")
            spot.set("kindRaw", PlaceKind.spot.rawValue)
            spot.set("latitude", 0.011)
            spot.set("longitude", 0.021)
            spot.setReference("parentID", "p-city-oo")
            spot.set("updatedAt", t0)
            store.apply(spot)
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.orphans.target(.placeParent, of: "p-spot-oo"), "p-city-oo")
        let afterBatch1 = try store.allRecords()
        XCTAssertEqual(
            afterBatch1.first(where: { $0.key == SyncRecordKey(.place, "p-spot-oo") })?.string("parentID"),
            "p-city-oo",
            "orphan placeParent link must stay visible in snapshot records until parent arrives"
        )
        try assertMatchesFreshWholeRead(store)

        // Batch 2: MediaItems arrive (m-oo points to existing spot + missing trip; m-late-place points to missing place).
        store.performRemoteBatch {
            var m1 = makePartnerMediaRecord(id: "m-oo")
            m1.setReference("tripID", "t-oo")
            m1.setReference("placeID", "p-spot-oo")
            store.apply(m1)

            var m2 = makePartnerMediaRecord(id: "m-late-place")
            m2.setReference("tripID", "t-oo")
            m2.setReference("placeID", "p-spot-late")
            store.apply(m2)
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.orphans.target(.mediaPlace, of: "m-late-place"), "p-spot-late")

        let afterBatch2 = try store.allRecords()
        XCTAssertEqual(
            afterBatch2.first(where: { $0.key == SyncRecordKey(.mediaItem, "m-late-place") })?.string("placeID"),
            "p-spot-late",
            "orphan mediaPlace link must stay visible in snapshot records until place arrives"
        )
        try assertMatchesFreshWholeRead(store)

        // Batch 3: remaining parents arrive (Trip, Tag, city Place, late spot Place).
        store.performRemoteBatch {
            var trip = SyncRecord(type: .trip, id: "t-oo")
            trip.set("name", "Out-of-Order Trip")
            trip.set("startDate", t0)
            trip.set("endDate", t0.addingTimeInterval(86_400))
            trip.set("updatedAt", t0)
            store.apply(trip)

            var tag = SyncRecord(type: .tag, id: "tg-oo")
            tag.set("displayName", "Cliffs")
            tag.set("normalizedName", "cliffs")
            tag.set("updatedAt", t0)
            store.apply(tag)

            var city = SyncRecord(type: .place, id: "p-city-oo")
            city.set("name", "Coastal City")
            city.set("kindRaw", PlaceKind.city.rawValue)
            city.set("latitude", 0.01)
            city.set("longitude", 0.02)
            city.set("updatedAt", t0)
            store.apply(city)

            var lateSpot = SyncRecord(type: .place, id: "p-spot-late")
            lateSpot.set("name", "Late Spot")
            lateSpot.set("kindRaw", PlaceKind.spot.rawValue)
            lateSpot.set("latitude", 0.012)
            lateSpot.set("longitude", 0.022)
            lateSpot.set("updatedAt", t0)
            store.apply(lateSpot)
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1, "cross-batch out-of-order parent arrivals must stay incremental")
        XCTAssertTrue(store.orphans.waiting(.placeParent, on: "p-city-oo").isEmpty)
        XCTAssertTrue(store.orphans.waiting(.mediaPlace, on: "p-spot-late").isEmpty)
        try assertMatchesFreshWholeRead(store)

        // Verify every SwiftData relationship is linked.
        let mOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-oo" })).first)
        let mLate = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-late-place" })).first)
        let spotOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Place>(predicate: #Predicate { $0.id == "p-spot-oo" })).first)
        let memOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-oo" })).first)
        let revOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MemoryRevision>(predicate: #Predicate { $0.id == "rev-oo" })).first)
        let mtOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { $0.id == "m-oo:tg-oo" })).first)
        let favOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.mediaID == "m-oo" })).first)
        let poOO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>(predicate: #Predicate { $0.id == "po-oo" })).first)

        XCTAssertEqual(mOO.trip?.id, "t-oo")
        XCTAssertEqual(mOO.place?.id, "p-spot-oo")
        XCTAssertEqual(mLate.trip?.id, "t-oo")
        XCTAssertEqual(mLate.place?.id, "p-spot-late")
        XCTAssertEqual(spotOO.parent?.id, "p-city-oo")
        XCTAssertEqual(memOO.mediaItem?.id, "m-oo")
        XCTAssertEqual(revOO.memory?.id, "mem-oo")
        XCTAssertEqual(mtOO.mediaItem?.id, "m-oo")
        XCTAssertEqual(mtOO.tag?.id, "tg-oo")
        XCTAssertEqual(favOO.mediaItem?.id, "m-oo")
        XCTAssertEqual(poOO.mediaItem?.id, "m-oo")
        XCTAssertEqual(poOO.placeID, "p-spot-oo")
    }

    func testOutOfOrderLateLocalEditNoticeDoesNotRegressNewerRemoteWriteAndDeleteBeforeInsertIsSafe() throws {
        let (main, syncContext) = try makeContexts()
        try seedMultiRowLibrary(main, count: 3)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // T1: mainContext edits c-0, notification buffered in debounce.
        let localComment = try XCTUnwrap(main.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-0" })).first)
        let staleLocalNotice = try captureDidSave(main) {
            localComment.text = "Older local text"
            localComment.updatedAt = t0.addingTimeInterval(10)
        }

        // T2: Newer remote write to c-0 arrives and saves on syncContext first.
        store.apply(makeCommentRecord(id: "c-0", memoryID: "mem-0", text: "Newer remote text", at: t0.addingTimeInterval(50)))
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // T3: Earlier T1 local notice arrives late -> snapshot re-reads latest committed SQLite value (never regresses).
        store.noteLocalChanges(staleLocalNotice)
        let records = try store.allRecords()
        XCTAssertEqual(
            records.first(where: { $0.key == SyncRecordKey(.comment, "c-0") })?.string("text"),
            "Newer remote text"
        )
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(store)

        // Remote deletion arriving BEFORE the record has ever been inserted is a safe no-op.
        let earlyDelete = store.applyDeletion(SyncRecordKey(.comment, "c-arrives-later"))
        XCTAssertTrue(earlyDelete.isEmpty)
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Record later arrives and inserts cleanly.
        store.apply(makeCommentRecord(id: "c-arrives-later", memoryID: "mem-0", text: "Arrived after delete", at: t0.addingTimeInterval(60)))
        try store.save()
        let afterLateInsert = try store.allRecords()
        XCTAssertEqual(
            afterLateInsert.first(where: { $0.key == SyncRecordKey(.comment, "c-arrives-later") })?.string("text"),
            "Arrived after delete"
        )
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(store)
    }

    func testDuplicateRemoteRecordsAndDeletionsAreIdempotent() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        // Prime snapshot.
        _ = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        var trip = SyncRecord(type: .trip, id: "t-dup")
        trip.set("name", "Duplicate Trip")
        trip.set("startDate", t0)
        trip.set("endDate", t0.addingTimeInterval(86_400))
        trip.set("updatedAt", t0)

        var place = SyncRecord(type: .place, id: "p-dup")
        place.set("name", "Dup Spot")
        place.set("kindRaw", PlaceKind.spot.rawValue)
        place.set("latitude", 0.01)
        place.set("longitude", 0.02)
        place.set("updatedAt", t0)

        var tag = SyncRecord(type: .tag, id: "tg-dup")
        tag.set("displayName", "DupTag")
        tag.set("normalizedName", "duptag")
        tag.set("updatedAt", t0)

        var media = makePartnerMediaRecord(id: "m-dup")
        media.setReference("tripID", "t-dup")
        media.setReference("placeID", "p-dup")

        let memory = makeMemoryRecord(id: "mem-dup", mediaID: "m-dup", text: "Dup memory", author: partnerAccount, at: t0)
        let comment = makeCommentRecord(id: "c-dup", memoryID: "mem-dup", text: "Dup comment", at: t0)

        var mediaTag = SyncRecord(type: .mediaTag, id: "m-dup:tg-dup")
        mediaTag.setReference("mediaID", "m-dup")
        mediaTag.setReference("tagID", "tg-dup")
        mediaTag.set("updatedAt", t0)

        var fav = SyncRecord(type: .favorite, id: "m-dup:\(partnerAccount)")
        fav.setReference("mediaID", "m-dup")
        fav.set("accountID", partnerAccount)
        fav.set("isFavorite", true)
        fav.set("changedAt", t0)

        var po = SyncRecord(type: .placeOverride, id: "po-dup")
        po.setReference("mediaID", "m-dup")
        po.setReference("placeID", "p-dup")
        po.set("accountID", partnerAccount)
        po.set("nameOverride", "Dup Spot Name")
        po.set("updatedAt", t0)

        var person = SyncRecord(type: .person, id: "person-dup")
        person.set("name", "Taylor")
        person.set("hidden", false)
        person.set("ownerAccountID", SyncAccountMap.localAlias)
        person.set("relation", "friend")
        person.set("createdAt", t0)
        person.set("updatedAt", t0)

        let batch: [SyncRecord] = [trip, place, tag, media, memory, comment, mediaTag, fav, po, person]

        // Apply the exact same records TWICE inside one batch.
        store.performRemoteBatch {
            for record in batch { store.apply(record) }
            for record in batch { store.apply(record) }
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        let afterFirstPass = try store.allRecords()
        XCTAssertEqual(afterFirstPass.count, batch.count, "duplicate applies in one batch must not create duplicate rows")
        try assertMatchesFreshWholeRead(store)

        // Apply the exact same records AGAIN in a second batch.
        store.performRemoteBatch {
            for record in batch { store.apply(record) }
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        let afterSecondPass = try store.allRecords()
        XCTAssertEqual(afterSecondPass.map(\.digest), afterFirstPass.map(\.digest), "repeated batch arrival must be idempotent")
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaItem>()).count, 1)
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<Memory>()).count, 1)
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<Comment>()).count, 1)
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaTag>()).count, 1)
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<Favorite>()).count, 1)
        XCTAssertEqual(try syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>()).count, 1)
        try assertMatchesFreshWholeRead(store)

        // Duplicate deletion of the same Comment & MediaItem is idempotent and stays incremental.
        let firstCommentDel = store.applyDeletion(SyncRecordKey(.comment, "c-dup"))
        XCTAssertEqual(firstCommentDel, [SyncRecordKey(.comment, "c-dup")])
        try store.save()
        let secondCommentDel = store.applyDeletion(SyncRecordKey(.comment, "c-dup"))
        XCTAssertTrue(secondCommentDel.isEmpty)
        try store.save()

        let firstMediaDel = store.applyDeletion(SyncRecordKey(.mediaItem, "m-dup"))
        XCTAssertTrue(firstMediaDel.contains(SyncRecordKey(.mediaItem, "m-dup")))
        XCTAssertTrue(firstMediaDel.contains(SyncRecordKey(.memory, "mem-dup")))
        try store.save()
        let secondMediaDel = store.applyDeletion(SyncRecordKey(.mediaItem, "m-dup"))
        XCTAssertTrue(secondMediaDel.isEmpty)
        try store.save()

        XCTAssertEqual(store.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(store)
    }

    // MARK: - 3. Batch link: empty, 3,000-photo huge batch, partial linked, mid-batch failure & retry

    func testPerformRemoteBatchEmptyBatchAndNonMediaOnlyBatch() throws {
        let (main, syncContext) = try makeContexts()
        try seedMultiRowLibrary(main, count: 3)
        let store = makeStore(syncContext)

        try assertMatchesFreshWholeRead(store)
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 0)

        // 1. Completely empty performRemoteBatch {}
        store.performRemoteBatch {}
        try store.save()
        XCTAssertNil(store.takeApplyError())
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 0)
        try assertMatchesFreshWholeRead(store)

        // 2. Direct linkChildren(ofMediaBatch: [:]) no-op
        try SyncModelApplier.linkChildren(ofMediaBatch: [:], in: syncContext)
        XCTAssertFalse(syncContext.hasChanges)

        // 3. Batch containing only non-MediaItem records
        store.performRemoteBatch {
            store.apply(makeCommentRecord(id: "c-only-batch", memoryID: "mem-0", text: "No media here", at: t0.addingTimeInterval(15)))
        }
        try store.save()
        XCTAssertNil(store.takeApplyError())
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        XCTAssertEqual(store.snapshot.rowsReread, 1)
        try assertMatchesFreshWholeRead(store)

        // 4. Subsequent MediaItem batch still links orphans (confirming activeMediaLinkBatch reset cleanly).
        syncContext.insert(Memory(id: "mem-after-empty", text: "Waiting", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "m-after-empty"))
        try syncContext.save()
        store.snapshot.invalidate()
        _ = try store.allRecords()
        let wholeBefore = store.snapshot.wholeReads

        store.performRemoteBatch {
            store.apply(makePartnerMediaRecord(id: "m-after-empty"))
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, wholeBefore)
        let linked = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-after-empty" })).first)
        XCTAssertEqual(linked.mediaItem?.id, "m-after-empty")
    }

    func testPerformRemoteBatchHandles3000PhotosAcrossEightChunks() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        let total = 3_000
        let tag = Tag(id: "tg-bulk-3000", displayName: "Bulk3000", updatedAt: t0)
        syncContext.insert(tag)

        // Every 400-ID chunk boundary (8 chunks: 0..399, 400..799, ..., 2800..2999).
        let boundaryIndices: Set<Int> = [
            0, 399, 400, 799, 800, 1199, 1200, 1599,
            1600, 1999, 2000, 2399, 2400, 2799, 2800, total - 1
        ]
        for i in 0..<total {
            let mediaID = "bulk-3k-\(i)"
            syncContext.insert(Memory(
                id: "bm-\(i)",
                text: "Bulk memory \(i)",
                authorAccountID: partnerAccount,
                createdAt: t0,
                updatedAt: t0,
                mediaID: mediaID
            ))
            if boundaryIndices.contains(i) {
                syncContext.insert(MediaTag(id: "bmt-\(i)", mediaID: mediaID, tagID: tag.id, updatedAt: t0, tag: tag))
                syncContext.insert(Favorite(id: "bf-\(i)", mediaID: mediaID, accountID: partnerAccount, isFavorite: true, changedAt: t0))
                syncContext.insert(Moments.PlaceOverride(id: "bpo-\(i)", mediaID: mediaID, accountID: partnerAccount, nameOverride: "Spot \(i)", updatedAt: t0))
            }
        }
        try syncContext.save()

        // Prime snapshot before the 3,000-photo batch arrives.
        _ = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        store.performRemoteBatch {
            for i in 0..<total {
                store.apply(makePartnerMediaRecord(id: "bulk-3k-\(i)"))
            }
        }
        try store.save()

        XCTAssertNil(store.takeApplyError())
        XCTAssertEqual(store.snapshot.wholeReads, 1, "3,000-photo remote batch must refresh snapshot incrementally without a whole read")

        let items = try syncContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, total)

        let memories = try syncContext.fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.count, total)
        XCTAssertTrue(memories.allSatisfy { $0.mediaItem?.id == $0.mediaID }, "all 3,000 orphan memories across 8 chunks must link")

        let mediaTags = try syncContext.fetch(FetchDescriptor<MediaTag>())
        XCTAssertEqual(mediaTags.count, boundaryIndices.count)
        XCTAssertTrue(mediaTags.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        let favorites = try syncContext.fetch(FetchDescriptor<Favorite>())
        XCTAssertEqual(favorites.count, boundaryIndices.count)
        XCTAssertTrue(favorites.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        let overrides = try syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>())
        XCTAssertEqual(overrides.count, boundaryIndices.count)
        XCTAssertTrue(overrides.allSatisfy { $0.mediaItem?.id == $0.mediaID })

        try assertMatchesFreshWholeRead(store)
    }

    func testPerformRemoteBatchWithPartiallyLinkedChildrenAndUnrelatedOrphans() throws {
        let (_, syncContext) = try makeContexts()
        let store = makeStore(syncContext)

        let tag = Tag(id: "tg-part", displayName: "Partial", updatedAt: t0)
        syncContext.insert(tag)

        // 1. p-already: already in store with all 4 child rows already linked.
        let already = MediaItem(id: "p-already", captureDate: t0, width: 1000, height: 800, title: "", updatedAt: t0)
        already.sourceRaw = SyncModelCoding.sharedSourceRaw
        already.ownerAccountID = partnerAccount
        syncContext.insert(already)
        syncContext.insert(Memory(id: "mem-already", text: "Already linked", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaItem: already))
        syncContext.insert(MediaTag(id: "mt-already", updatedAt: t0, mediaItem: already, tag: tag))
        syncContext.insert(Favorite(id: "fav-already", mediaID: "p-already", accountID: partnerAccount, isFavorite: true, changedAt: t0, mediaItem: already))
        syncContext.insert(Moments.PlaceOverride(id: "po-already", mediaID: "p-already", accountID: partnerAccount, nameOverride: "Already", updatedAt: t0, mediaItem: already))

        // 2. p-mixed: already in store with 1 linked memory + 1 unlinked orphan memory + 1 unlinked orphan favorite.
        let mixed = MediaItem(id: "p-mixed", captureDate: t0, width: 1000, height: 800, title: "", updatedAt: t0)
        mixed.sourceRaw = SyncModelCoding.sharedSourceRaw
        mixed.ownerAccountID = partnerAccount
        syncContext.insert(mixed)
        syncContext.insert(Memory(id: "mem-mixed-linked", text: "Already linked on mixed", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaItem: mixed))
        syncContext.insert(Memory(id: "mem-mixed-orphan", text: "Orphan on mixed", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "p-mixed"))
        syncContext.insert(Favorite(id: "fav-mixed-orphan", mediaID: "p-mixed", accountID: partnerAccount, isFavorite: true, changedAt: t0))

        // 3. p-new: not yet in store, with unlinked orphans across all 4 tables.
        syncContext.insert(Memory(id: "mem-new-orphan", text: "Orphan on new", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "p-new"))
        syncContext.insert(MediaTag(id: "mt-new-orphan", mediaID: "p-new", tagID: tag.id, updatedAt: t0, tag: tag))
        syncContext.insert(Favorite(id: "fav-new-orphan", mediaID: "p-new", accountID: partnerAccount, isFavorite: true, changedAt: t0))
        syncContext.insert(Moments.PlaceOverride(id: "po-new-orphan", mediaID: "p-new", accountID: partnerAccount, nameOverride: "New", updatedAt: t0))

        // 4. p-absent: NOT in this batch, with unlinked orphans across all 4 tables (must stay unlinked).
        syncContext.insert(Memory(id: "mem-absent", text: "Absent", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "p-absent"))
        syncContext.insert(MediaTag(id: "mt-absent", mediaID: "p-absent", tagID: tag.id, updatedAt: t0, tag: tag))
        syncContext.insert(Favorite(id: "fav-absent", mediaID: "p-absent", accountID: partnerAccount, isFavorite: true, changedAt: t0))
        syncContext.insert(Moments.PlaceOverride(id: "po-absent", mediaID: "p-absent", accountID: partnerAccount, nameOverride: "Absent", updatedAt: t0))
        try syncContext.save()

        _ = try store.allRecords()
        XCTAssertEqual(store.snapshot.wholeReads, 1)

        // Apply p-already (re-applied), p-mixed (re-applied), p-new, and p-childless.
        store.performRemoteBatch {
            store.apply(makePartnerMediaRecord(id: "p-already"))
            store.apply(makePartnerMediaRecord(id: "p-mixed"))
            store.apply(makePartnerMediaRecord(id: "p-new"))
            store.apply(makePartnerMediaRecord(id: "p-childless"))
        }
        try store.save()
        XCTAssertEqual(store.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(store)

        // Verify already-linked stayed intact without duplication.
        let alreadyAfter = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "p-already" })).first)
        XCTAssertEqual(alreadyAfter.memories.map(\.id), ["mem-already"])
        XCTAssertEqual(alreadyAfter.mediaTags.map(\.id), ["mt-already"])

        // Verify mixed has both its pre-linked and newly-linked orphans.
        let mixedAfter = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "p-mixed" })).first)
        XCTAssertEqual(Set(mixedAfter.memories.map(\.id)), ["mem-mixed-linked", "mem-mixed-orphan"])
        let mixedFav = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.id == "fav-mixed-orphan" })).first)
        XCTAssertEqual(mixedFav.mediaItem?.id, "p-mixed")

        // Verify p-new has all 4 orphans linked and p-childless has 0 children.
        let newAfter = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "p-new" })).first)
        XCTAssertEqual(newAfter.memories.map(\.id), ["mem-new-orphan"])
        XCTAssertEqual(newAfter.mediaTags.map(\.id), ["mt-new-orphan"])
        let newFav = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.id == "fav-new-orphan" })).first)
        XCTAssertEqual(newFav.mediaItem?.id, "p-new")
        let newPO = try XCTUnwrap(syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>(predicate: #Predicate { $0.id == "po-new-orphan" })).first)
        XCTAssertEqual(newPO.mediaItem?.id, "p-new")
        let childlessAfter = try XCTUnwrap(syncContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "p-childless" })).first)
        XCTAssertTrue(childlessAfter.memories.isEmpty)

        // Verify p-absent's orphans were NOT touched or mis-linked.
        XCTAssertNil(try syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-absent" })).first?.mediaItem)
        XCTAssertNil(try syncContext.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { $0.id == "mt-absent" })).first?.mediaItem)
        XCTAssertNil(try syncContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.id == "fav-absent" })).first?.mediaItem)
        XCTAssertNil(try syncContext.fetch(FetchDescriptor<Moments.PlaceOverride>(predicate: #Predicate { $0.id == "po-absent" })).first?.mediaItem)
    }

    func testPerformRemoteBatchRecoversFromMidBatchApplyFlushLinkAndSaveFailuresOnRetry() throws {
        // Case A: Mid-batch failure while applying the 3rd of 6 MediaItems, then full batch retry.
        do {
            let (_, syncContext) = try makeContexts()
            let store = makeStore(syncContext)
            for i in 0..<6 {
                syncContext.insert(Memory(id: "rm-\(i)", text: "Retry \(i)", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "m-retry-\(i)"))
            }
            try syncContext.save()
            _ = try store.allRecords()

            var callIndex = 0
            let simulatedError = NSError(domain: "SyncBatchTests", code: 101, userInfo: [NSLocalizedDescriptionKey: "Mid-batch apply failure"])
            store.injectApplyError = {
                callIndex += 1
                return callIndex == 3 ? simulatedError : nil
            }

            store.performRemoteBatch {
                for i in 0..<6 {
                    store.apply(makePartnerMediaRecord(id: "m-retry-\(i)"))
                }
            }
            try store.save()
            XCTAssertNotNil(store.takeApplyError(), "mid-batch apply error must surface through takeApplyError()")
            XCTAssertNil(try syncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "rm-2" })).first?.mediaItem)

            // Retry full batch once error clears -> item 2 is inserted & linked, items 0/1/3/4/5 are not duplicated.
            store.injectApplyError = nil
            store.performRemoteBatch {
                for i in 0..<6 {
                    store.apply(makePartnerMediaRecord(id: "m-retry-\(i)"))
                }
            }
            try store.save()
            XCTAssertNil(store.takeApplyError())
            XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaItem>()).count, 6)
            let memories = try syncContext.fetch(FetchDescriptor<Memory>())
            XCTAssertTrue(memories.allSatisfy { $0.mediaItem?.id == $0.mediaID })
            try assertMatchesFreshWholeRead(store)
        }

        // Case B: Failure specifically during flushDeferredMediaLinks() after all MediaItems applied, then retry.
        do {
            let (_, syncContext) = try makeContexts()
            let store = makeStore(syncContext)
            for i in 0..<4 {
                let mediaID = "m-flush-\(i)"
                syncContext.insert(Memory(id: "fm-\(i)", text: "Flush \(i)", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: mediaID))
                syncContext.insert(Favorite(id: "ff-\(i)", mediaID: mediaID, accountID: partnerAccount, isFavorite: true, changedAt: t0))
            }
            try syncContext.save()
            _ = try store.allRecords()

            // Calls 1..4 are apply(MediaItem); call 5 is flushDeferredMediaLinks().
            var performCalls = 0
            let flushError = NSError(domain: "SyncBatchTests", code: 102, userInfo: [NSLocalizedDescriptionKey: "Batch link flush failure"])
            store.injectApplyError = {
                performCalls += 1
                return performCalls == 5 ? flushError : nil
            }

            store.performRemoteBatch {
                for i in 0..<4 {
                    store.apply(makePartnerMediaRecord(id: "m-flush-\(i)"))
                }
            }
            XCTAssertNotNil(store.takeApplyError(), "flushDeferredMediaLinks failure must surface via takeApplyError()")
            XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaItem>()).count, 4)
            let unlinkedBeforeRetry = try syncContext.fetch(FetchDescriptor<Memory>())
            XCTAssertTrue(unlinkedBeforeRetry.allSatisfy { $0.mediaItem == nil }, "orphans stay unlinked when flush fails")

            // Retry batch once transient error clears -> existing MediaItems re-enter batch and link all orphans.
            store.injectApplyError = nil
            store.performRemoteBatch {
                for i in 0..<4 {
                    store.apply(makePartnerMediaRecord(id: "m-flush-\(i)"))
                }
            }
            try store.save()
            XCTAssertNil(store.takeApplyError())
            XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaItem>()).count, 4, "retry must not duplicate MediaItems")
            XCTAssertTrue(try syncContext.fetch(FetchDescriptor<Memory>()).allSatisfy { $0.mediaItem?.id == $0.mediaID })
            XCTAssertTrue(try syncContext.fetch(FetchDescriptor<Favorite>()).allSatisfy { $0.mediaItem?.id == $0.mediaID })
            try assertMatchesFreshWholeRead(store)
        }

        // Case C: Batch link succeeds, then save() throws once, then retry save() succeeds cleanly.
        do {
            let (_, syncContext) = try makeContexts()
            let store = makeStore(syncContext)
            for i in 0..<3 {
                syncContext.insert(Memory(id: "sm-\(i)", text: "Save retry \(i)", authorAccountID: partnerAccount, createdAt: t0, updatedAt: t0, mediaID: "m-savefail-\(i)"))
            }
            try syncContext.save()
            _ = try store.allRecords()

            store.performRemoteBatch {
                for i in 0..<3 {
                    store.apply(makePartnerMediaRecord(id: "m-savefail-\(i)"))
                }
            }
            let saveErr = NSError(domain: "SyncBatchTests", code: 103, userInfo: [NSLocalizedDescriptionKey: "Transient save error"])
            store.injectSaveError = { saveErr }
            XCTAssertThrowsError(try store.save())

            store.injectSaveError = nil
            try store.save()
            XCTAssertEqual(try syncContext.fetch(FetchDescriptor<MediaItem>()).count, 3)
            XCTAssertTrue(try syncContext.fetch(FetchDescriptor<Memory>()).allSatisfy { $0.mediaItem?.id == $0.mediaID })
            try assertMatchesFreshWholeRead(store)
        }
    }

    // MARK: - 4. Joining share when local library already holds the same photo (dedup)

    func testJoiningShareWhenLocalAlreadyHasSamePhotoDeduplicatesAndMergesThroughSwiftData() throws {
        let server = InMemorySyncServer()
        let (_, hisContext) = try makeContexts()
        let (herMain, herSyncContext) = try makeContexts()

        // Owner's library: shared trip t1 with m-same + m-his-only and memories on both.
        let hisTrip = Trip(id: "t1", name: "Shared Alps", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        let hisSame = MediaItem(
            id: "m-same", captureDate: t0, width: 4000, height: 3000, title: "IMG_SAME.HEIC",
            trip: hisTrip, updatedAt: t0, originalContentHash: "sha-same-photo", localDayKey: "2023-11-14"
        )
        let hisOnly = MediaItem(
            id: "m-his-only", captureDate: t0.addingTimeInterval(60), width: 4000, height: 3000, title: "IMG_HIS.HEIC",
            trip: hisTrip, updatedAt: t0, originalContentHash: "sha-his-only", localDayKey: "2023-11-14"
        )
        let hisMemSame = Memory(id: "his-mem-same", text: "His note on shared photo", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: hisSame)
        let hisMemOnly = Memory(id: "his-mem-only", text: "His note on his photo", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: hisOnly)
        for model in [hisTrip, hisSame, hisOnly, hisMemSame, hisMemOnly] as [any PersistentModel] {
            hisContext.insert(model)
        }
        try hisContext.save()

        // Partner's library ALREADY has the exact same photo locally (her original file in her own trip + private memory).
        let herTrip = Trip(id: "her-trip", name: "My Alps", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        let herSame = MediaItem(
            id: "m-same", captureDate: t0, width: 4000, height: 3000, title: "MY_SAME.HEIC",
            trip: herTrip, updatedAt: t0, originalBookmarkData: Data([0x01, 0x02]),
            originalFileName: "MY_SAME.HEIC", originalContentHash: "sha-same-photo", localDayKey: "2023-11-14"
        )
        let herPrivateMem = Memory(id: "her-priv-mem", text: "Her private note", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: herSame)
        herMain.insert(herTrip)
        herMain.insert(herSame)
        herMain.insert(herPrivateMem)
        try herMain.save()

        let hisStore = SwiftDataSyncStore(
            context: hisContext,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let herStore = SwiftDataSyncStore(
            context: herSyncContext,
            accounts: SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )

        let hisSync = SyncCoordinator(
            accounts: hisStore.accounts,
            state: try SyncStateStore(folder: makeTempFolder("join-dedup-his")),
            database: .privateDatabase,
            local: hisStore
        )
        let herSync = SyncCoordinator(
            accounts: herStore.accounts,
            state: try SyncStateStore(folder: makeTempFolder("join-dedup-hers")),
            database: .sharedDatabase,
            local: herStore
        )
        let hisDriver = InMemorySyncDriver(coordinator: hisSync, server: server)
        let herDriver = InMemorySyncDriver(coordinator: herSync, server: server)

        // Prime partner snapshot before joining the share.
        _ = try herStore.allRecords()
        XCTAssertEqual(herStore.snapshot.wholeReads, 1)

        // Owner shares t1 and pushes.
        let hisRecords = try hisStore.allRecords()
        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: hisRecords))
        hisDriver.send()

        // Partner joins share via batched remote fetch.
        herStore.performRemoteBatch {
            herDriver.fetch()
        }
        try herStore.save()
        XCTAssertNil(herStore.takeApplyError())
        XCTAssertEqual(herStore.snapshot.wholeReads, 1, "joining share with local duplicate photo must stay incremental")

        let herRecordsAfterJoin = try herStore.allRecords()
        let herZoneTrips = Set(herRecordsAfterJoin.filter { $0.type == .trip && herSync.isInZone($0.key) }.map(\.id))
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(herZoneTrips), records: herRecordsAfterJoin))
        herSync.reconcile(localRecords: herRecordsAfterJoin)
        herDriver.send()
        hisStore.performRemoteBatch { hisDriver.fetch() }
        try hisStore.save()

        // Phase 1 assertions: zero duplicate MediaItem, local copy stays hers, his memory links to her copy, her private memory stays private.
        let herItemsPhase1 = try herSyncContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(Set(herItemsPhase1.map(\.id)), ["m-same", "m-his-only"])
        XCTAssertEqual(herItemsPhase1.count, 2, "joining share must not duplicate the locally existing photo")
        let herSamePhase1 = try XCTUnwrap(herItemsPhase1.first(where: { $0.id == "m-same" }))
        XCTAssertEqual(herSamePhase1.sourceRaw, MediaSource.file.rawValue, "local original source must stay intact")
        XCTAssertNil(herSamePhase1.ownerAccountID, "local copy remains owned by partner until joined")
        XCTAssertEqual(herSamePhase1.trip?.id, "her-trip")
        XCTAssertEqual(Set(herSamePhase1.memories.map(\.id)), ["her-priv-mem", "his-mem-same"], "his memory on the same photo must link to her copy")
        XCTAssertNil(try hisContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "her-priv-mem" })).first, "private memory must not leak before joining")
        try assertMatchesFreshWholeRead(herStore)

        // Phase 2: Partner moves her copy of m-same into the shared trip t1 -> merges into one photo and shares her memory.
        let sharedTripOnMain = try XCTUnwrap(herMain.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "t1" })).first)
        let herSameOnMain = try XCTUnwrap(herMain.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-same" })).first)
        let moveChanges = try captureDidSave(herMain) {
            herSameOnMain.trip = sharedTripOnMain
            herSameOnMain.tripID = "t1"
            herSameOnMain.updatedAt = t0.addingTimeInterval(120)
        }
        herStore.noteLocalChanges(moveChanges)

        let herRecordsAfterMove = try herStore.allRecords()
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: herRecordsAfterMove))
        herSync.reconcile(localRecords: herRecordsAfterMove)
        herStore.performRemoteBatch {
            herDriver.send()
            herDriver.sync()
        }
        try herStore.save()
        hisStore.performRemoteBatch { hisDriver.fetch() }
        try hisStore.save()

        XCTAssertEqual(try herSyncContext.fetch(FetchDescriptor<MediaItem>()).count, 2, "merging local photo into shared trip must keep exactly 1 row for m-same")
        XCTAssertEqual(try hisContext.fetch(FetchDescriptor<MediaItem>()).count, 2)
        let hisReceivedHerMem = try XCTUnwrap(hisContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "her-priv-mem" })).first)
        XCTAssertEqual(hisReceivedHerMem.text, "Her private note")
        XCTAssertEqual(hisReceivedHerMem.mediaItem?.id, "m-same")
        XCTAssertEqual(herStore.snapshot.wholeReads, 1)
        try assertMatchesFreshWholeRead(herStore)
        try assertMatchesFreshWholeRead(hisStore)
    }

    // MARK: - 5. Offline backlog recovery through SwiftData + incremental snapshot + batch-link

    func testOfflineBacklogCatchUpUpdatesIncrementalSnapshotAndLinksBatchInOnePass() throws {
        let server = InMemorySyncServer()
        let (hisMain, hisSyncContext) = try makeContexts()
        let (herMain, herSyncContext) = try makeContexts()

        // Seed initial shared trip on Owner Mac.
        try seedMultiRowLibrary(hisMain, count: 2)

        let hisStore = SwiftDataSyncStore(
            context: hisSyncContext,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let herStore = SwiftDataSyncStore(
            context: herSyncContext,
            accounts: SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )

        let hisFolder = makeTempFolder("offline-sd-his")
        let herFolder = makeTempFolder("offline-sd-hers")
        var hisSync = SyncCoordinator(accounts: hisStore.accounts, state: try SyncStateStore(folder: hisFolder), database: .privateDatabase, local: hisStore)
        var herSync = SyncCoordinator(accounts: herStore.accounts, state: try SyncStateStore(folder: herFolder), database: .sharedDatabase, local: herStore)
        var hisDriver = InMemorySyncDriver(coordinator: hisSync, server: server)
        var herDriver = InMemorySyncDriver(coordinator: herSync, server: server)

        // Initial share sync.
        let initialHis = try hisStore.allRecords()
        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: initialHis))
        hisDriver.send()
        herStore.performRemoteBatch { herDriver.fetch() }
        try herStore.save()
        let initialHers = try herStore.allRecords()
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: initialHers))
        try hisSync.flush()
        try herSync.flush()

        // Both snapshots are now primed at wholeReads == 1.
        XCTAssertEqual(hisStore.snapshot.wholeReads, 1)
        XCTAssertEqual(herStore.snapshot.wholeReads, 1)
        let hisToken = hisDriver.token
        let herToken = herDriver.token

        // Go offline.
        server.isReachable = false

        // Owner offline backlog: 15 new photos, 15 memories, 5 comments, 1 tag + 5 mediaTags, 5 favorites, edit mem-0, delete c-0.
        let hisTrip = try XCTUnwrap(hisMain.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "t1" })).first)
        let hisMem0 = try XCTUnwrap(hisMain.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-0" })).first)
        let hisC0 = try XCTUnwrap(hisMain.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-0" })).first)
        let ownerOfflineChanges = try captureDidSave(hisMain) {
            let offTag = Tag(id: "tg-offline", displayName: "Offline", updatedAt: t0.addingTimeInterval(100))
            hisMain.insert(offTag)
            for i in 0..<15 {
                let item = MediaItem(
                    id: "m-off-\(i)", captureDate: t0.addingTimeInterval(Double(100 + i)),
                    width: 4000, height: 3000, title: "Off \(i)", trip: hisTrip,
                    updatedAt: t0.addingTimeInterval(Double(100 + i)), localDayKey: "2023-11-14"
                )
                let mem = Memory(id: "mem-off-\(i)", text: "Offline mem \(i)", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0.addingTimeInterval(Double(100 + i)), mediaItem: item)
                hisMain.insert(item)
                hisMain.insert(mem)
                if i < 5 {
                    hisMain.insert(Comment(id: "c-off-\(i)", memoryID: "mem-off-\(i)", text: "Offline comment \(i)", createdAt: t0, updatedAt: t0.addingTimeInterval(Double(150 + i))))
                    hisMain.insert(MediaTag(id: "m-off-\(i):tg-offline", updatedAt: t0.addingTimeInterval(Double(150 + i)), mediaItem: item, tag: offTag))
                    hisMain.insert(Favorite(id: "m-off-\(i):\(SyncAccountMap.localAlias)", mediaID: "m-off-\(i)", accountID: SyncAccountMap.localAlias, isFavorite: true, changedAt: t0.addingTimeInterval(Double(150 + i)), mediaItem: item))
                }
            }
            hisMem0.text = "Edited offline on owner Mac"
            hisMem0.updatedAt = t0.addingTimeInterval(200)
            hisMain.delete(hisC0)
        }
        hisStore.noteLocalChanges(ownerOfflineChanges)
        let hisAfterOffline = try hisStore.allRecords()
        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: hisAfterOffline))
        hisSync.reconcile(localRecords: hisAfterOffline)
        let ownerPendingCount = hisSync.pending.count
        XCTAssertGreaterThan(ownerPendingCount, 40)
        hisDriver.send()
        XCTAssertEqual(hisSync.pending.count, ownerPendingCount, "offline send must keep all owner backlog queued")
        try hisSync.flush()

        // Partner offline backlog: 2 memories on m-1 + 1 comment on mem-1.
        let herM1 = try XCTUnwrap(herMain.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-1" })).first)
        let partnerOfflineChanges = try captureDidSave(herMain) {
            herMain.insert(Memory(id: "her-off-mem-1", text: "Her offline 1", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0.addingTimeInterval(210), mediaItem: herM1))
            herMain.insert(Memory(id: "her-off-mem-2", text: "Her offline 2", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0.addingTimeInterval(220), mediaItem: herM1))
            herMain.insert(Comment(id: "her-off-c-1", memoryID: "mem-1", text: "Her offline comment", createdAt: t0, updatedAt: t0.addingTimeInterval(230)))
        }
        herStore.noteLocalChanges(partnerOfflineChanges)
        let herAfterOffline = try herStore.allRecords()
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: herAfterOffline))
        herSync.reconcile(localRecords: herAfterOffline)
        XCTAssertEqual(herSync.pending.count, 3)
        herDriver.send()
        XCTAssertEqual(herSync.pending.count, 3)
        try herSync.flush()

        // Recreate coordinators from disk to prove pending queues survive relaunch while offline.
        hisSync = SyncCoordinator(accounts: hisStore.accounts, state: try SyncStateStore(folder: hisFolder), database: .privateDatabase, local: hisStore)
        herSync = SyncCoordinator(accounts: herStore.accounts, state: try SyncStateStore(folder: herFolder), database: .sharedDatabase, local: herStore)
        hisDriver = InMemorySyncDriver(coordinator: hisSync, server: server, token: hisToken)
        herDriver = InMemorySyncDriver(coordinator: herSync, server: server, token: herToken)
        XCTAssertEqual(hisSync.pending.count, ownerPendingCount)
        XCTAssertEqual(herSync.pending.count, 3)

        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: hisAfterOffline))
        // Reconnect: catch up in one pass while keeping snapshots incremental.
        server.isReachable = true
        hisDriver.send()
        XCTAssertTrue(hisSync.pending.isEmpty)

        herStore.performRemoteBatch {
            herDriver.fetch()
        }
        try herStore.save()
        XCTAssertNil(herStore.takeApplyError())

        let herRecordsAfterFetch = try herStore.allRecords()
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: herRecordsAfterFetch))
        herSync.reconcile(localRecords: herRecordsAfterFetch)
        herDriver.send()
        XCTAssertTrue(herSync.pending.isEmpty)

        hisStore.performRemoteBatch {
            hisDriver.fetch()
        }
        try hisStore.save()
        XCTAssertNil(hisStore.takeApplyError())

        // Verify Partner received & linked the entire offline backlog incrementally (zero extra whole reads!).
        XCTAssertEqual(herStore.snapshot.wholeReads, 1, "catching up a large offline backlog via performRemoteBatch must stay incremental")
        XCTAssertEqual(hisStore.snapshot.wholeReads, 1)

        for i in 0..<15 {
            let memID = "mem-off-\(i)"
            let mem = try XCTUnwrap(herSyncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == memID })).first)
            XCTAssertEqual(mem.mediaItem?.id, "m-off-\(i)")
            if i < 5 {
                let mtID = "m-off-\(i):tg-offline"
                let mt = try XCTUnwrap(herSyncContext.fetch(FetchDescriptor<MediaTag>(predicate: #Predicate { $0.id == mtID })).first)
                XCTAssertEqual(mt.mediaItem?.id, "m-off-\(i)")
                XCTAssertEqual(mt.tag?.id, "tg-offline")
            }
        }
        XCTAssertEqual(
            try herSyncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-0" })).first?.text,
            "Edited offline on owner Mac"
        )
        XCTAssertNil(try herSyncContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "c-0" })).first)

        // Verify Owner received & linked Partner's offline backlog.
        XCTAssertEqual(
            try hisSyncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "her-off-mem-1" })).first?.mediaItem?.id,
            "m-1"
        )
        XCTAssertEqual(
            try hisSyncContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "her-off-mem-2" })).first?.mediaItem?.id,
            "m-1"
        )
        XCTAssertEqual(
            try hisSyncContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.id == "her-off-c-1" })).first?.text,
            "Her offline comment"
        )

        try assertMatchesFreshWholeRead(herStore)
        try assertMatchesFreshWholeRead(hisStore)
    }

    // MARK: - Helpers

    private func makeContexts() throws -> (ModelContext, ModelContext) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let syncContext = ModelContext(container)
        syncContext.autosaveEnabled = false
        return (container.mainContext, syncContext)
    }

    private func makeStore(_ syncContext: ModelContext) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: syncContext,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
    }

    private func makeTempFolder(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "moments-edge-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempFolders.append(url)
        return url
    }

    private func seedMultiRowLibrary(_ context: ModelContext, count: Int) throws {
        let city = Place(id: "p-city", name: "Synthetic City", kind: .city, latitude: 0.01, longitude: 0.02, updatedAt: t0)
        let spot = Place(id: "p-spot", name: "Synthetic Spot", kind: .spot, latitude: 0.011, longitude: 0.021, parent: city, updatedAt: t0)
        let trip = Trip(id: "t1", name: "Synthetic trip", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        let tag = Tag(id: "tg1", displayName: "Beach", updatedAt: t0)
        context.insert(city)
        context.insert(spot)
        context.insert(trip)
        context.insert(tag)

        for i in 0..<count {
            let item = MediaItem(
                id: "m-\(i)", captureDate: t0.addingTimeInterval(Double(i * 60)),
                latitude: 0.011, longitude: 0.021, width: 4000, height: 3000,
                title: "Photo \(i)", place: spot, trip: trip, updatedAt: t0, localDayKey: "2023-11-14"
            )
            let memory = Memory(id: "mem-\(i)", text: "Local memory \(i)", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: item)
            let comment = Comment(id: "c-\(i)", memoryID: "mem-\(i)", text: "Local comment \(i)", createdAt: t0, updatedAt: t0)
            context.insert(item)
            context.insert(memory)
            context.insert(comment)
        }
        try context.save()
    }

    private func makePartnerMediaRecord(id: String) -> SyncRecord {
        var r = SyncRecord(type: .mediaItem, id: id)
        r.set("captureDate", t0)
        r.set("kindRaw", MediaKind.photo.rawValue)
        r.set("width", 4000)
        r.set("height", 3000)
        r.set("isScreenshot", false)
        r.set("ownerAccountID", partnerAccount)
        r.set("updatedAt", t0)
        r.set("updatedBy", partnerAccount)
        return r
    }

    private func makeMemoryRecord(id: String, mediaID: String, text: String, author: String, at date: Date) -> SyncRecord {
        var r = SyncRecord(type: .memory, id: id)
        r.setReference("mediaID", mediaID)
        r.set("text", text)
        r.set("authorAccountID", author)
        r.set("createdAt", t0)
        r.set("revision", 1)
        r.set("updatedAt", date)
        r.set("updatedBy", author)
        return r
    }

    private func makeCommentRecord(id: String, memoryID: String, text: String, at date: Date) -> SyncRecord {
        var r = SyncRecord(type: .comment, id: id)
        r.setReference("memoryID", memoryID)
        r.set("text", text)
        r.set("authorAccountID", partnerAccount)
        r.set("createdAt", t0)
        r.set("updatedAt", date)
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
        let freshStore = SwiftDataSyncStore(
            context: ModelContext(store.context.container),
            accounts: store.accounts,
            orphans: store.orphans
        )
        let fresh = try freshStore.allRecords()
        XCTAssertEqual(kept.map(\.digest).sorted(), fresh.map(\.digest).sorted(), file: file, line: line)
        XCTAssertEqual(kept.count, fresh.count, file: file, line: line)
    }
}
