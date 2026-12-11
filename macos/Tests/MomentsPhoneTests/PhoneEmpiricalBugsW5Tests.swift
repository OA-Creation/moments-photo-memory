import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Regression tests for Item 85 W5 empirical iPhone bug fixes:
/// - V3-A1: unedited writing sessions never poison `memoryDrafts` or hide later synced memories
/// - V3-A7: `PhonePeople` observes `store.relationRevision` and mirrors `.me` / `.partner` into `AuthorNames`
/// - V3-A8: `PhoneActions.commentDrafts` and `RecentDayMemoryStore.readIDs` persist across restarts
/// - V3-A9: iPhone AI failure copy never says "Mac", and `memoryUpdatedDates()` sorts recent partner writes by write time
/// - V3-A10: `MomentsGridProjection` diacritic folding, batch comments/favorites, and `MomentsInputsCache`
/// - V3-A11: `PhoneActions.collectionMemories(forChapter:dayKeys:)` projects trip and day memories
@MainActor
final class PhoneEmpiricalBugsW5Tests: XCTestCase {
    private var wasReplicaEnabled = false
    private var suites: [String] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suites = []
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let name = "moments.test.w5.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    // MARK: V3-A1 — Unedited-session poisoning

    func testLeavingUneditedPhotoDoesNotHideMemorySyncedLaterFromMac() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60)
        )
        let built: Bool = await buildShelf(session)
        XCTAssertTrue(built)

        let chapter: TimelineTrip = try XCTUnwrap(session.shelf.chapter(id: DemoSeeder.thirdDemoTripID))
        let photoID: String = try XCTUnwrap(chapter.orderedItems.first { (item: TimelineItemSnapshot) -> Bool in
            !item.memories.contains(where: \.isOwn)
        }?.id)

        // View the unwritten photo without typing, then leave.
        session.actions.beginWriting(for: photoID)
        XCTAssertTrue(session.actions.isWriting(photoID: photoID))
        XCTAssertNil(session.actions.memoryDrafts[photoID])
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        XCTAssertFalse(session.actions.isWriting(photoID: photoID))
        XCTAssertNil(session.actions.memoryDrafts[photoID])

        // Simulate a memory arriving later from Mac via sync.
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        let item: MediaItem = try XCTUnwrap(try session.container.mainContext.fetch(descriptor).first)
        let syncedMemory = Memory(
            text: "Synced from Mac after viewing on iPhone.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item
        )
        session.container.mainContext.insert(syncedMemory)
        try session.container.mainContext.save()

        XCTAssertEqual(
            session.actions.memoryText(for: photoID),
            "Synced from Mac after viewing on iPhone."
        )
    }

    // MARK: V3-A7 — AuthorNames mirroring & relationRevision

    func testPhonePeopleObservesRelationRevisionAndMirrorsAuthorNames() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let defaults: UserDefaults = makeIsolatedDefaults()

        let me = Person(id: "person-me", name: "Maple", hidden: false)
        let partner = Person(id: "person-partner", name: "Yuki", hidden: false)
        context.insert(me)
        context.insert(partner)

        let encodedRelations = try XCTUnwrap(LibraryDecisions.encode([
            "person-me": PersonRelation.kind(.me).storedValue,
            "person-partner": PersonRelation.kind(.partner).storedValue,
        ]))
        context.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: encodedRelations))
        try context.save()

        let store = LibraryStore()
        let phonePeople = PhonePeople(
            store: store,
            context: context,
            avatars: nil,
            authorNamesDefaults: defaults
        )
        let keyBefore: Int = phonePeople.buildKey
        store.relationsChanged()
        let keyAfter: Int = phonePeople.buildKey
        XCTAssertNotEqual(keyBefore, keyAfter, "buildKey must observe store.relationRevision")

        phonePeople.refresh()
        XCTAssertEqual(defaults.string(forKey: AuthorNames.myNameKey), "Maple")
        XCTAssertEqual(defaults.string(forKey: AuthorNames.partnerNameKey), "Yuki")
        XCTAssertEqual(
            AuthorNames.label(isOwn: true, myName: defaults.string(forKey: AuthorNames.myNameKey) ?? "", partnerName: ""),
            "Maple"
        )
        XCTAssertEqual(
            AuthorNames.label(isOwn: false, myName: "", partnerName: defaults.string(forKey: AuthorNames.partnerNameKey) ?? ""),
            "Yuki"
        )
    }

    // MARK: V3-A8 — Comment drafts & Recent readIDs persistence

    func testCommentDraftsPersistAcrossPhoneActionsInstancesAndClearOnSend() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        _ = try DemoSeeder.seedSharedChapters(context: context)
        let store = LibraryStore()
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let defaults: UserDefaults = makeIsolatedDefaults()
        let memoryID = "demo-memory-D0031-me"

        let first = PhoneActions(
            store: store,
            context: context,
            notes: notes,
            commentDraftsDefaults: defaults
        )
        first.setCommentDraft("Unsent reply before backgrounding", for: memoryID)
        XCTAssertEqual(first.commentDraft(for: memoryID), "Unsent reply before backgrounding")

        // Recreate PhoneActions as if the app restarted after background termination.
        let restored = PhoneActions(
            store: store,
            context: context,
            notes: notes,
            commentDraftsDefaults: defaults
        )
        XCTAssertEqual(restored.commentDraft(for: memoryID), "Unsent reply before backgrounding")

        // Sending the comment clears the persisted draft.
        XCTAssertNotNil(restored.addComment("Unsent reply before backgrounding", to: memoryID))
        let afterSend = PhoneActions(
            store: store,
            context: context,
            notes: notes,
            commentDraftsDefaults: defaults
        )
        XCTAssertEqual(afterSend.commentDraft(for: memoryID), "")
    }

    func testRecentReadIDsPersistAcrossRestarts() {
        let defaults: UserDefaults = makeIsolatedDefaults()
        let first = RecentDayMemoryStore(persistsIn: defaults)
        XCTAssertTrue(first.readIDs.isEmpty)

        first.markRead(["mem-1", "comment-2"])
        XCTAssertEqual(first.readIDs, ["mem-1", "comment-2"])

        let reloaded = RecentDayMemoryStore(persistsIn: defaults)
        XCTAssertEqual(reloaded.readIDs, ["mem-1", "comment-2"])
    }

    // MARK: V3-A9 — iOS AI failure copy & Recent writtenAt sorting

    func testWritingAIReminderCopyNeverMentionsMacOnIOS() {
        let unavailable: String = WritingAIReminderLine.localizedShortReason(for: .unavailable)
        let offline: String = WritingAIReminderLine.localizedShortReason(for: .offline)
        XCTAssertFalse(unavailable.isEmpty)
        XCTAssertFalse(offline.isEmpty)
        XCTAssertFalse(unavailable.localizedCaseInsensitiveContains("mac"), "iPhone copy must not say Mac: \(unavailable)")
        XCTAssertFalse(offline.localizedCaseInsensitiveContains("mac"), "iPhone copy must not say Mac: \(offline)")
    }

    func testRecentPartnerMemoriesOnOlderPhotosSortByUpdatedAt() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let oldPhotoDate = Date(timeIntervalSince1970: 1_600_000_000)
        let newPhotoDate = Date(timeIntervalSince1970: 1_750_000_000)
        let oldWriteDate = Date(timeIntervalSince1970: 1_760_000_000)
        let brandNewWriteDate = Date(timeIntervalSince1970: 1_770_000_000)

        let oldPhoto = MediaItem(id: "old-photo", captureDate: oldPhotoDate)
        let newPhoto = MediaItem(id: "new-photo", captureDate: newPhotoDate)
        context.insert(oldPhoto)
        context.insert(newPhoto)

        let recentMemoryOnOldPhoto = Memory(
            id: "mem-on-old-photo",
            text: "Just remembered this evening!",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: brandNewWriteDate,
            updatedAt: brandNewWriteDate,
            mediaItem: oldPhoto
        )
        let olderMemoryOnNewPhoto = Memory(
            id: "mem-on-new-photo",
            text: "Written earlier on a newer photo.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: oldWriteDate,
            updatedAt: oldWriteDate,
            mediaItem: newPhoto
        )
        context.insert(recentMemoryOnOldPhoto)
        context.insert(olderMemoryOnNewPhoto)
        try context.save()

        let store = LibraryStore()
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let actions = PhoneActions(store: store, context: context, notes: notes)
        let dates: [String: Date] = actions.memoryUpdatedDates()

        XCTAssertEqual(dates["mem-on-old-photo"], brandNewWriteDate)
        XCTAssertEqual(dates["mem-on-new-photo"], oldWriteDate)

        let feed: RecentFeed = RecentFeed.build(
            activities: [
                RecentActivityInput(
                    id: "mem-on-new-photo",
                    kind: .memory,
                    isOwn: false,
                    chapterID: "c1",
                    chapterName: "Chapter",
                    photoID: "new-photo",
                    memoryID: "mem-on-new-photo",
                    text: olderMemoryOnNewPhoto.text,
                    writtenAt: dates["mem-on-new-photo"],
                    sortDate: newPhotoDate
                ),
                RecentActivityInput(
                    id: "mem-on-old-photo",
                    kind: .memory,
                    isOwn: false,
                    chapterID: "c1",
                    chapterName: "Chapter",
                    photoID: "old-photo",
                    memoryID: "mem-on-old-photo",
                    text: recentMemoryOnOldPhoto.text,
                    writtenAt: dates["mem-on-old-photo"],
                    sortDate: oldPhotoDate
                ),
            ],
            chapters: []
        )
        XCTAssertEqual(feed.updates.first?.photoID, "old-photo")
    }

    // MARK: V3-A10 — Diacritic search folding & MomentsInputsCache

    func testMomentsSearchFoldsDiacriticsAndCaseAndCachesInputs() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let entry = MomentsPhotoEntry(
            id: "p-french",
            chapterID: "trip-1",
            chapterName: "Zürich & Côte d'Azur",
            title: "",
            date: now,
            isVideo: false,
            isFavorite: false,
            writers: .me,
            placeNames: ["Café de Flore"],
            memoryTexts: ["Bétonnage au coucher du soleil"],
            commentTexts: ["Crème brûlée was unforgettable"]
        )
        let section = MomentsSectionInput(
            id: "trip-1",
            chapterID: "trip-1",
            title: "Zürich & Côte d'Azur",
            startDate: now,
            endDate: now,
            isShared: true,
            photos: [entry]
        )

        XCTAssertEqual(
            MomentsGridProjection.sections(from: [section], searchQuery: "betonnage").flatMap(\.photos).map(\.id),
            ["p-french"]
        )
        XCTAssertEqual(
            MomentsGridProjection.sections(from: [section], searchQuery: "cafe zurich").flatMap(\.photos).map(\.id),
            ["p-french"]
        )
        XCTAssertEqual(
            MomentsGridProjection.sections(from: [section], searchQuery: "creme brulee").flatMap(\.photos).map(\.id),
            ["p-french"]
        )

        let cache = MomentsInputsCache()
        _ = cache.inputs(key: 42) { [section] }
        _ = cache.inputs(key: 42) { [section] }
        _ = cache.inputs(key: 42) { [section] }
        XCTAssertEqual(cache.buildCount, 1, "repeated keystrokes with unchanged revision key must not rebuild inputs")

        _ = cache.inputs(key: 43) { [section] }
        XCTAssertEqual(cache.buildCount, 2, "revision bump must invalidate cache")
    }

    // MARK: V3-A11 — CollectionMemory wiring for ChapterReadPage

    func testCollectionMemoriesProjectsTripAndDayEntriesForChapter() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = Date(timeIntervalSince1970: 1_760_003_600)

        context.insert(CollectionMemory(
            id: "cm-trip-own",
            scope: .trip,
            scopeKey: "trip-kyoto",
            text: "Best autumn trip together.",
            authorAccountID: MomentsAccount.localID,
            createdAt: t1
        ))
        context.insert(CollectionMemory(
            id: "cm-day-partner",
            scope: .day,
            scopeKey: "2026-11-29",
            text: "Rainy walk through the bamboo grove.",
            authorAccountID: "partner-account",
            createdAt: t2
        ))
        context.insert(CollectionMemory(
            id: "cm-other-trip",
            scope: .trip,
            scopeKey: "trip-other",
            text: "Should not leak into Kyoto.",
            authorAccountID: MomentsAccount.localID,
            createdAt: t1
        ))
        context.insert(CollectionMemory(
            id: "cm-other-day",
            scope: .day,
            scopeKey: "2026-12-15",
            text: "Different day.",
            authorAccountID: MomentsAccount.localID,
            createdAt: t2
        ))
        try context.save()

        let store = LibraryStore()
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let actions = PhoneActions(store: store, context: context, notes: notes)
        let memories: [ChapterReadCollectionMemory] = actions.collectionMemories(
            forChapter: "trip-kyoto",
            dayKeys: ["2026-11-29"]
        )

        XCTAssertEqual(memories.map(\.id), ["cm-trip-own", "cm-day-partner"])
        XCTAssertEqual(memories[0].scope, .trip)
        XCTAssertTrue(memories[0].isOwn)
        XCTAssertEqual(memories[1].scope, .day)
        XCTAssertFalse(memories[1].isOwn)
    }

    // MARK: Helpers

    private func buildShelf(_ session: PhoneSession) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            _ = await session.shelf.refresh()
            if session.shelf.isBuilt { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return session.shelf.isBuilt
    }
}
