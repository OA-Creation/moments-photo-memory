import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Local iPhone page plumbing: thumbnails by photo ID (including runtime
/// DemoChapters pictures), writing memories (debounced drafts, leaving and
/// returning without loss, offline finish, and shared `PhotoNoteService`
/// organizing), comments, and favorite toggles. In-memory stores only;
/// nothing reaches iCloud or the disk.
@MainActor
final class PhoneActionsTests: XCTestCase {
    private var wasEnabled = false

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasEnabled
    }

    // MARK: Thumbnails

    func testDemoThumbnailsRenderAndCacheByPhotoID() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let photoID: String = try XCTUnwrap(session.shelf.cards.first?.coverPhotoIDs.first)

        XCTAssertNil(session.thumbnails.cachedImage(for: photoID, width: 200, height: 150))
        let loaded: ThumbnailImage? = await session.thumbnails.image(for: photoID, width: 200, height: 150)
        let image: ThumbnailImage = try XCTUnwrap(loaded)
        XCTAssertEqual(image.cgImage?.width, 200)
        XCTAssertEqual(image.cgImage?.height, 150)
        XCTAssertNotNil(session.thumbnails.cachedImage(for: photoID, width: 200, height: 150))

        let loadedScaled: ThumbnailImage? = await session.thumbnails.image(for: photoID, size: CGSize(width: 80, height: 60), scale: 2)
        let scaled: ThumbnailImage = try XCTUnwrap(loadedScaled)
        XCTAssertEqual(scaled.cgImage?.width, 160)
        XCTAssertEqual(scaled.cgImage?.height, 120)

        let missing: ThumbnailImage? = await session.thumbnails.image(for: "no-such-photo", width: 200, height: 150)
        XCTAssertNil(missing)
        let zero: ThumbnailImage? = await session.thumbnails.image(for: photoID, width: 0, height: 150)
        XCTAssertNil(zero)
    }

    // MARK: Who can see a photo

    /// The shelf leaves out a photo whose chapter this phone does not have,
    /// but the photo still says which chapter it is in.
    func testAPhotoInAChapterThisPhoneDoesNotHaveStillNamesIt() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built: Bool = await built(session)
        XCTAssertTrue(built)
        let context: ModelContext = session.container.mainContext
        context.insert(MediaItem(id: "synthetic-elsewhere", tripID: "not-on-this-phone"))
        try context.save()
        await session.shelf.refresh()

        XCTAssertNil(session.shelf.photo(id: "synthetic-elsewhere"))
        XCTAssertEqual(session.actions.storedChapterID(ofPhoto: "synthetic-elsewhere"), "not-on-this-phone")
    }

    func testOpeningTheChapterOfAPhotoGoesBackToItOrOpensItOnTop() {
        let router = PhoneRouter()
        router.tab = .chapters
        router.chaptersPath = [.chapter("A"), .photo("p", memoryID: nil)]
        router.showChapter("A")
        XCTAssertEqual(router.chaptersPath, [.chapter("A")])

        router.tab = .moments
        router.momentsPath = [.photo("p", memoryID: nil)]
        router.showChapter("A")
        XCTAssertEqual(router.momentsPath, [.photo("p", memoryID: nil), .chapter("A")])
    }

    // MARK: Writing memories

    func testWritingMemoryAutosavesDraftFinishesAndOrganizes() async throws {
        let organizer = RecordingOrganizer()
        let notes = PhotoNoteService(makeOrganizers: { [organizer] })
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .milliseconds(40)
        )
        let built: Bool = await built(session)
        XCTAssertTrue(built)

        let chapter: TimelineTrip = try XCTUnwrap(session.shelf.chapter(id: DemoSeeder.thirdDemoTripID))
        let photoID: String = try XCTUnwrap(chapter.orderedItems.first { (item: TimelineItemSnapshot) -> Bool in
            !item.memories.contains(where: \.isOwn)
        }?.id)

        session.actions.beginWriting(for: photoID)
        XCTAssertTrue(session.actions.isWriting(photoID: photoID))
        session.actions.updateDraft("Synthetic draft words.", for: photoID)
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Synthetic draft words.")

        let draftSaved: Bool = await waitUntil { session.actions.draftSavedCount[photoID] == 1 }
        XCTAssertTrue(draftSaved, "pausing while typing saves the draft locally")
        XCTAssertEqual(try ownMemory(for: photoID, in: session)?.text, "Synthetic draft words.")
        XCTAssertTrue(organizer.received.isEmpty, "AI organizing waits until Done")

        session.actions.updateDraft("Synthetic draft words.\nSecond line.", for: photoID)
        XCTAssertTrue(session.actions.finishWriting(for: photoID))
        XCTAssertFalse(session.actions.isWriting(photoID: photoID))
        XCTAssertNil(session.actions.memoryDrafts[photoID])
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID], 1)
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Synthetic draft words.\nSecond line.")

        let stored: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(stored.text, "Synthetic draft words.\nSecond line.")
        XCTAssertTrue(stored.revisions.isEmpty, "a draft pause on a new memory creates no edit history")

        let organized: Bool = await waitUntil { organizer.received == ["Synthetic draft words.\nSecond line."] }
        XCTAssertTrue(organized, "finishing hands the added words to the shared PhotoNoteService")

        let reflectedInShelf: Bool = await waitUntil {
            _ = await session.shelf.refresh()
            return session.shelf.photo(id: photoID)?.memories.contains { (snippet: TimelineMemorySnippet) -> Bool in
                snippet.isOwn && snippet.text == "Synthetic draft words.\nSecond line."
            } ?? false
        }
        XCTAssertTrue(reflectedInShelf)
    }

    func testLeavingAndReturningKeepsDraftTextAndFinishesOffline() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .offline,
            autosaveDelay: .seconds(60)
        )
        XCTAssertFalse(session.status.facts.isOnline)
        let built: Bool = await built(session)
        XCTAssertTrue(built)

        let chapter: TimelineTrip = try XCTUnwrap(session.shelf.chapter(id: DemoSeeder.thirdDemoTripID))
        let photoID: String = try XCTUnwrap(chapter.orderedItems.first { (item: TimelineItemSnapshot) -> Bool in
            !item.memories.contains(where: \.isOwn)
        }?.id)

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Written offline before leaving.", for: photoID)
        // Switching away before the pause timer fires still saves locally and keeps the draft.
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Written offline before leaving.")
        XCTAssertEqual(try ownMemory(for: photoID, in: session)?.text, "Written offline before leaving.")

        // Returning to the photo restores the same sitting and text.
        session.actions.beginWriting(for: photoID)
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Written offline before leaving.")

        XCTAssertTrue(session.actions.finishWriting("Written offline and finished.", for: photoID))
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Written offline and finished.")
        XCTAssertEqual(try ownMemory(for: photoID, in: session)?.text, "Written offline and finished.")
        XCTAssertNil(session.sharing, "stage 1 writes stay local and never send to iCloud")
    }

    func testEditingExistingMemoryKeepsOneRevisionPerSitting() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60)
        )
        let photoID = "D0031"
        let original: String = try XCTUnwrap(ownMemory(for: photoID, in: session)?.text)

        session.actions.beginWriting(for: photoID)
        XCTAssertEqual(session.actions.memoryText(for: photoID), original)

        session.actions.updateDraft("Synthetic mid-sitting edit.", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        session.actions.updateDraft("Synthetic final edit.", for: photoID)
        XCTAssertTrue(session.actions.finishWriting(for: photoID))

        let updated: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(updated.text, "Synthetic final edit.")
        XCTAssertEqual(updated.revisions.count, 1)
        XCTAssertEqual(updated.revisions.first?.text, original)
    }

    func testDebounceDraftSaveResetsWhileTypingAndDoesNotCallAIUntilLeaving() async throws {
        let organizer = RecordingOrganizer()
        let notes = PhotoNoteService(makeOrganizers: { [organizer] })
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .milliseconds(120)
        )
        let photoID = "D0028"

        XCTAssertEqual(PhoneActions.defaultAutosaveDelay, .milliseconds(1_200))

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Part 1", for: photoID)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(session.actions.draftSavedCount[photoID] ?? 0, 0, "rapid edits must debounce local draft save")

        session.actions.updateDraft("Part 1 and part 2", for: photoID)
        let saved: Bool = await waitUntil { session.actions.draftSavedCount[photoID] == 1 }
        XCTAssertTrue(saved, "pausing past the debounce window must auto-save the draft locally")
        XCTAssertEqual(try ownMemory(for: photoID, in: session)?.text, "Part 1 and part 2")
        XCTAssertTrue(organizer.received.isEmpty, "debounced draft save must never trigger AI while still typing")

        // Leaving commits and triggers AI once, non-blocking.
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let organized: Bool = await waitUntil {
            organizer.received == ["Part 1 and part 2"] && session.actions.aiOrganizedCount(for: photoID) == 1
        }
        XCTAssertTrue(organized, "leaving after editing must trigger AI and increment organizedCount")
        XCTAssertNotNil(session.actions.aiLastOrganizedAt(for: photoID))
    }

    func testLeavingWithoutTextChangeNeverTriggersDuplicateAIAndChangedTextReRequests() async throws {
        let organizer = RecordingOrganizer()
        let notes = PhotoNoteService(makeOrganizers: { [organizer] })
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let photoID = "D0028"

        // 1. Write and leave -> 1 AI call.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor breeze at dusk.", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let firstSent: Bool = await waitUntil { organizer.received.count == 1 }
        XCTAssertTrue(firstSent)

        // 2. Redundant leaveWriting (e.g., onDisappear after backdrop tap) -> still 1 AI call.
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(organizer.received.count, 1)

        // 3. Re-enter, type then revert to identical text (with whitespace) -> still 1 AI call.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor breeze at dusk. extra", for: photoID)
        session.actions.updateDraft("  Harbor breeze at dusk.  ", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(organizer.received.count, 1, "unchanged trimmed text must never trigger a duplicate AI request")

        // 4. Re-enter and genuinely change text -> triggers a second AI call with only the newly added words.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor breeze at dusk. Warm tea after.", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let secondSent: Bool = await waitUntil { organizer.received.count == 2 }
        XCTAssertTrue(secondSent, "changed text must trigger a new AI request")
        XCTAssertEqual(organizer.received[1], "Warm tea after.")
    }

    func testLeavingWithoutChangesHasZeroSideEffectsNoSaveNoFinishCountNoAI() async throws {
        let organizer = RecordingOrganizer()
        let notes = PhotoNoteService(makeOrganizers: { [organizer] })
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let photoID = "D0028"

        // Case 1: Unwritten photo — open editor, leave untouched / whitespace-only / typed-then-deleted.
        session.actions.beginWriting(for: photoID)
        XCTAssertFalse(session.actions.hasUncommittedEdits(for: photoID))
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("   \n ", for: photoID)
        XCTAssertFalse(session.actions.hasUncommittedEdits(for: photoID))
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Temp", for: photoID)
        session.actions.updateDraft("", for: photoID)
        XCTAssertFalse(session.actions.hasUncommittedEdits(for: photoID))
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(try ownMemory(for: photoID, in: session), "unchanged leave on unwritten photo must not save")
        XCTAssertEqual(session.actions.draftSavedCount[photoID] ?? 0, 0, "whitespace/reverted draft must not show Draft saved")
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID] ?? 0, 0, "unchanged leave must not trigger paper plane or haptic")
        XCTAssertTrue(organizer.received.isEmpty, "unchanged leave must not request AI")
        XCTAssertFalse(session.actions.isOrganizingMemory(for: photoID))
        XCTAssertEqual(session.actions.aiOrganizedCount(for: photoID), 0)
        XCTAssertNil(session.actions.aiFailure(for: photoID))

        // Case 2: Saved photo — commit once, then re-enter and leave without net changes.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Quiet pier at dawn.", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let firstOrganized: Bool = await waitUntil {
            organizer.received == ["Quiet pier at dawn."] && session.actions.aiOrganizedCount(for: photoID) == 1
        }
        XCTAssertTrue(firstOrganized)

        let savedBefore: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        let savedRevisionBefore: Int = savedBefore.revision
        let savedHistoryCountBefore: Int = savedBefore.revisions.count
        let finishedCountBefore: Int = session.actions.memoryFinishedCount[photoID] ?? 0
        let draftSavedBefore: Int = session.actions.draftSavedCount[photoID] ?? 0

        // 2a. Open editor and leave immediately without typing.
        session.actions.beginWriting(for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

        // 2b. Open editor, add only surrounding whitespace, trigger draft save and leave.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("  Quiet pier at dawn. \n", for: photoID)
        XCTAssertFalse(session.actions.hasUncommittedEdits(for: photoID))
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

        try? await Task.sleep(for: .milliseconds(50))
        let savedAfterQuiet: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(savedAfterQuiet.text, "Quiet pier at dawn.")
        XCTAssertEqual(savedAfterQuiet.revision, savedRevisionBefore, "unchanged leave must not write to SwiftData")
        XCTAssertEqual(savedAfterQuiet.revisions.count, savedHistoryCountBefore, "unchanged leave must not create edit history")
        XCTAssertEqual(session.actions.draftSavedCount[photoID] ?? 0, draftSavedBefore, "whitespace-only saveDraft must not bump draftSavedCount")
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID] ?? 0, finishedCountBefore, "unchanged leave must not trigger paper plane or haptic")
        XCTAssertEqual(organizer.received.count, 1, "unchanged leave must not re-request AI")
        XCTAssertEqual(session.actions.aiOrganizedCount(for: photoID), 1)

        // 2c. Type extra words, flush an intermediate draft save, revert back to original, and leave:
        // restores stored text cleanly without bumping finish count or firing AI.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Quiet pier at dawn. Extra", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        session.actions.updateDraft("Quiet pier at dawn.", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try ownMemory(for: photoID, in: session)?.text, "Quiet pier at dawn.")
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID] ?? 0, finishedCountBefore, "reverted text must not trigger paper plane or haptic")
        XCTAssertEqual(organizer.received.count, 1, "reverted text must not re-request AI")
    }

    func testUnchangedLeaveNeverOverwritesConcurrentRemoteUpdate() async throws {
        // B1 regression test: leaving without net edits while a concurrent sync
        // updated the stored memory must perform zero writes, create zero conflict
        // revisions, and never invoke onLocalSave.
        let organizer = RecordingOrganizer()
        let notes = PhotoNoteService(makeOrganizers: { [organizer] })
        var localSaveEvents = 0
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60),
            onLocalSave: { saved, deleted in
                if !saved.isEmpty || !deleted.isEmpty {
                    localSaveEvents += 1
                }
            }
        )
        let photoID = "D0028"

        // Seed initial saved memory.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor walk", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let initialSaved: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(initialSaved.text, "Harbor walk")

        let savesBefore = localSaveEvents
        let finishedBefore = session.actions.memoryFinishedCount[photoID] ?? 0

        // Case A: User enters editor, types a space (or edits then reverts inside 1.2 s without saving),
        // while Mac sync delivers a newer version.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor walk ", for: photoID)

        initialSaved.text = "Harbor walk (Mac v2)"
        initialSaved.revision += 1
        try session.container.mainContext.save()
        let remoteRevisionA: Int = initialSaved.revision

        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let afterLeaveA: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(afterLeaveA.text, "Harbor walk (Mac v2)", "unchanged leave must never overwrite a newer synced version")
        XCTAssertEqual(afterLeaveA.revision, remoteRevisionA)
        XCTAssertTrue(afterLeaveA.revisions.isEmpty, "unchanged leave must never create a conflict revision")
        XCTAssertEqual(localSaveEvents, savesBefore, "unchanged leave must never trigger onLocalSave")
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID] ?? 0, finishedBefore)

        // Case B: Even after an intermediate pause draft was saved locally, if a concurrent
        // remote sync subsequently updated stored text, reverting back to textAtStart and leaving
        // must still preserve the newer remote text rather than overwriting it.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Harbor walk (Mac v2) temp", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        let savesAfterIntermediate = localSaveEvents

        afterLeaveA.text = "Harbor walk (Mac v3)"
        afterLeaveA.revision += 1
        try session.container.mainContext.save()
        let remoteRevisionB: Int = afterLeaveA.revision
        let historyBeforeB: Int = afterLeaveA.revisions.count

        session.actions.updateDraft("Harbor walk (Mac v2)", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let afterLeaveB: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(afterLeaveB.text, "Harbor walk (Mac v3)", "reverting after remote sync must not overwrite remote v3")
        XCTAssertEqual(afterLeaveB.revision, remoteRevisionB)
        XCTAssertEqual(afterLeaveB.revisions.count, historyBeforeB)
        XCTAssertEqual(localSaveEvents, savesAfterIntermediate)

        // Case C (B1-R2 regression): Clearing an existing memory and pausing past 1.2 s
        // triggers an intermediate delete (setting baseline = nil). Undoing/restoring the
        // original text and leaving before the next pause must restore the memory instead
        // of silently losing it.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        XCTAssertNil(try ownMemory(for: photoID, in: session), "intermediate clear draft should delete stored memory")

        let finishedBeforeC: Int = session.actions.memoryFinishedCount[photoID] ?? 0
        session.actions.updateDraft("Harbor walk (Mac v3)", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let afterLeaveC: Memory = try XCTUnwrap(
            ownMemory(for: photoID, in: session),
            "restoring original text after an intermediate clear draft must not silently lose the memory"
        )
        XCTAssertEqual(afterLeaveC.text, "Harbor walk (Mac v3)")
        XCTAssertEqual(session.actions.memoryFinishedCount[photoID] ?? 0, finishedBeforeC)

        // Case D: After an intermediate clear draft (baseline = nil), if a concurrent remote
        // sync arrives with a new memory before the user restores original text and leaves,
        // the remote memory must be preserved with zero local writes.
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        XCTAssertNil(try ownMemory(for: photoID, in: session))
        let savesBeforeD: Int = localSaveEvents

        let itemForD: MediaItem = try XCTUnwrap(
            try session.container.mainContext.fetch(
                FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })
            ).first
        )
        let remoteCreated = Memory(
            text: "Harbor walk (Mac v4)",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: itemForD
        )
        session.container.mainContext.insert(remoteCreated)
        try session.container.mainContext.save()

        session.actions.updateDraft("Harbor walk (Mac v3)", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let afterLeaveD: Memory = try XCTUnwrap(ownMemory(for: photoID, in: session))
        XCTAssertEqual(afterLeaveD.text, "Harbor walk (Mac v4)", "concurrent remote memory after intermediate clear must be preserved")
        XCTAssertEqual(localSaveEvents, savesBeforeD)
    }

    func testWillTerminateAndBackgroundNotificationsSynchronouslyFlushPendingDrafts() throws {
        // B2 regression test: edits inside the 1.2 s debounce window must flush
        // synchronously to SwiftData on willTerminate and didEnterBackground notifications.
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60)
        )
        let unwrittenIDs: [String] = try session.container.mainContext
            .fetch(FetchDescriptor<MediaItem>())
            .filter { $0.ownMemory == nil }
            .map(\.id)
            .sorted()
        XCTAssertGreaterThanOrEqual(unwrittenIDs.count, 2, "demo seed should provide at least two unwritten photos")
        let editedID: String = unwrittenIDs[0]
        let untouchedID: String = unwrittenIDs[1]

        session.actions.beginWriting(for: editedID)
        session.actions.updateDraft("Typed right before termination.", for: editedID)
        session.actions.beginWriting(for: untouchedID)
        XCTAssertNil(try ownMemory(for: editedID, in: session), "debounce timer should not have fired yet")
        XCTAssertNil(try ownMemory(for: untouchedID, in: session), "untouched photo must start unwritten")

        NotificationCenter.default.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(
            try ownMemory(for: editedID, in: session)?.text,
            "Typed right before termination.",
            "willTerminateNotification must synchronously flush pending drafts"
        )
        XCTAssertNil(try ownMemory(for: untouchedID, in: session), "untouched sitting must not write on termination")

        session.actions.updateDraft("Typed right before background.", for: editedID)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(
            try ownMemory(for: editedID, in: session)?.text,
            "Typed right before background.",
            "didEnterBackgroundNotification must synchronously flush pending drafts"
        )
    }

    func testManualRetryWhenNoModelKeepsQueuedNoteIntact() async throws {
        // S3 regression test: tapping Retry while Settings is half-edited (.notSetUp -> .noModel)
        // must keep the queued PhotoNote and failure intact instead of dropping it permanently.
        let defaultsName = "PhoneActionsRetryNoModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(defaultsName))

        let organizer = ScriptedPhoneOrganizer(outcomes: [
            .failure(AIFailure(.offline)),
            .failure(AIFailure(.notSetUp)),
            .success(NoteOrganizerResult(placeName: "Recovered Harbor")),
        ])
        let notes = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults)
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let photoID = "D0028"

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Queued note before half-edited settings.", for: photoID)
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let failedOffline: Bool = await waitUntil {
            !session.actions.isOrganizingMemory(for: photoID)
                && session.actions.aiFailure(for: photoID)?.kind == .offline
        }
        XCTAssertTrue(failedOffline)

        // Manual retry hits .notSetUp (.noModel): queued PhotoNote must survive.
        XCTAssertTrue(session.actions.retryOrganizing(for: photoID))
        let finishedNoModelAttempt: Bool = await waitUntil {
            organizer.attempts == 2 && !session.actions.isOrganizingMemory(for: photoID)
        }
        XCTAssertTrue(finishedNoModelAttempt)

        let survivingNotes: [PhotoNote] = try session.container.mainContext.fetch(
            FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.mediaID == photoID })
        )
        XCTAssertEqual(survivingNotes.count, 1, "manual Retry on .noModel must keep the queued PhotoNote intact")
        XCTAssertNotNil(session.actions.aiFailure(for: photoID), "failure should remain retryable after .noModel")

        // Once Settings finishes, tapping Retry again succeeds cleanly.
        XCTAssertTrue(session.actions.retryOrganizing(for: photoID))
        let recovered: Bool = await waitUntil {
            !session.actions.isOrganizingMemory(for: photoID)
                && session.actions.aiFailure(for: photoID) == nil
                && session.actions.aiOrganizedCount(for: photoID) == 1
        }
        XCTAssertTrue(recovered, "subsequent Retry after model setup must organize the preserved note")
        XCTAssertEqual(session.actions.placeFix(for: photoID)?.writtenName, "Recovered Harbor")
    }

    func testOfflineQueueAutoRetriesWhenNetworkReturnsAndManualRetryClearsFailureReasons() async throws {
        let defaultsName = "PhoneActionsOfflineRetryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(defaultsName))

        // Part A: Offline queues the note and automatically retries when network returns.
        let offlineOrganizer = ScriptedPhoneOrganizer(outcomes: [
            .failure(AIFailure(.offline)),
            .success(NoteOrganizerResult(placeName: "Demo harbor")),
        ])
        let offlineNotes = PhotoNoteService(makeOrganizers: { [offlineOrganizer] }, defaults: defaults)
        let offlineSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: offlineNotes,
            autosaveDelay: .seconds(60)
        )
        offlineNotes.start(context: offlineSession.container.mainContext, watchingNetwork: false, firstRoundAfter: nil)
        offlineNotes.networkChanged(online: false)

        let photoID = "D0028"
        offlineSession.actions.beginWriting(for: photoID)
        offlineSession.actions.updateDraft("Walked past the harbor offline.", for: photoID)
        XCTAssertTrue(offlineSession.actions.leaveWriting(for: photoID))

        let failedOffline: Bool = await waitUntil {
            !offlineSession.actions.isOrganizingMemory(for: photoID)
                && offlineSession.actions.aiFailure(for: photoID)?.kind == .offline
        }
        XCTAssertTrue(failedOffline, "offline failure must be surfaced immediately with .offline kind")
        XCTAssertEqual(offlineOrganizer.attempts, 1)

        // Network returns -> automatically retries queued note and clears failure.
        offlineNotes.networkChanged(online: true)
        await offlineNotes.roundFinished()
        let recovered: Bool = await waitUntil {
            offlineSession.actions.aiFailure(for: photoID) == nil
                && offlineSession.actions.aiOrganizedCount(for: photoID) == 1
        }
        XCTAssertTrue(recovered, "returning online must auto-retry queued offline note")
        XCTAssertEqual(offlineOrganizer.attempts, 2)
        XCTAssertEqual(offlineSession.actions.placeFix(for: photoID)?.writtenName, "Demo harbor")

        // Part B: Quota used up and invalid key expose clear failure reasons and succeed on manual Retry.
        for failureKind in [AIFailure.Kind.quotaUsedUp, AIFailure.Kind.badKey] {
            let organizer = ScriptedPhoneOrganizer(outcomes: [
                .failure(AIFailure(failureKind, status: failureKind == .badKey ? 401 : 429)),
                .success(NoteOrganizerResult()),
            ])
            let notes = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults)
            let session = try PhoneSession.openInMemory(
                scenario: .threeChapters,
                notes: notes,
                autosaveDelay: .seconds(60)
            )
            session.actions.beginWriting(for: photoID)
            session.actions.updateDraft("Note testing \(failureKind.rawValue).", for: photoID)
            XCTAssertTrue(session.actions.leaveWriting(for: photoID))

            let surfaced: Bool = await waitUntil {
                !session.actions.isOrganizingMemory(for: photoID)
                    && session.actions.aiFailure(for: photoID)?.kind == failureKind
            }
            XCTAssertTrue(surfaced, "failure \(failureKind) must surface on PhoneActions.aiFailure")

            XCTAssertTrue(session.actions.retryOrganizing(for: photoID))
            let retried: Bool = await waitUntil {
                !session.actions.isOrganizingMemory(for: photoID)
                    && session.actions.aiFailure(for: photoID) == nil
                    && session.actions.aiOrganizedCount(for: photoID) == 1
            }
            XCTAssertTrue(retried, "tapping Retry must resend and clear \(failureKind)")
            XCTAssertEqual(organizer.attempts, 2)
        }
    }

    func testLeavingDoesNotBlockOnSlowNetworkAIRequest() async throws {
        let slowOrganizer = ScriptedPhoneOrganizer(
            outcomes: [.success(NoteOrganizerResult())],
            delay: .milliseconds(800)
        )
        let notes = PhotoNoteService(makeOrganizers: { [slowOrganizer] })
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let photoID = "D0028"
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Slow network check.", for: photoID)

        let start = ContinuousClock.now
        XCTAssertTrue(session.actions.leaveWriting(for: photoID))
        let elapsed = start.duration(to: ContinuousClock.now)
        XCTAssertLessThan(elapsed, .milliseconds(250), "leaving must return immediately while AI runs in background")
        XCTAssertTrue(session.actions.isOrganizingMemory(for: photoID), "AI request should still be running in background")

        let finished = await waitUntil {
            !session.actions.isOrganizingMemory(for: photoID)
                && session.actions.aiOrganizedCount(for: photoID) == 1
        }
        XCTAssertTrue(finished)
    }

    // MARK: Comments

    func testAddingReadingAndDeletingCommentsLocally() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let memoryID = "demo-memory-D0031-me"
        let before: [PhoneComment] = session.actions.comments(for: memoryID)
        XCTAssertEqual(before.count, 1)
        let partnerComment: PhoneComment = try XCTUnwrap(before.first)
        XCTAssertFalse(partnerComment.isOwn)

        session.actions.setCommentDraft("In progress reply", for: memoryID, parentCommentID: partnerComment.id)
        XCTAssertEqual(session.actions.commentDraft(for: memoryID, parentCommentID: partnerComment.id), "In progress reply")

        let reply: PhoneComment = try XCTUnwrap(
            session.actions.addComment("  Synthetic phone reply.  ", to: memoryID, replyingTo: partnerComment.id)
        )
        XCTAssertEqual(reply.text, "Synthetic phone reply.")
        XCTAssertTrue(reply.isOwn)
        XCTAssertEqual(reply.parentCommentID, partnerComment.id)
        XCTAssertEqual(session.actions.commentDraft(for: memoryID, parentCommentID: partnerComment.id), "")

        let root: PhoneComment = try XCTUnwrap(
            session.actions.addComment("Synthetic top-level comment.", to: memoryID)
        )
        XCTAssertNil(root.parentCommentID)

        let threads: [PhoneCommentThread] = session.actions.commentThreads(for: memoryID)
        XCTAssertEqual(threads.count, 2)
        XCTAssertEqual(threads[0].root.id, partnerComment.id)
        XCTAssertEqual(threads[0].replies.map(\.id), [reply.id])
        XCTAssertEqual(threads[1].root.id, root.id)
        XCTAssertTrue(threads[1].replies.isEmpty)
        XCTAssertEqual(session.actions.commentCount(for: memoryID), 3)

        let savedInStore: [Comment] = try session.container.mainContext.fetch(
            FetchDescriptor<Comment>(predicate: #Predicate<Comment> { $0.memoryID == memoryID })
        )
        XCTAssertEqual(savedInStore.count, 3)

        XCTAssertNil(session.actions.addComment("   ", to: memoryID))
        XCTAssertNil(session.actions.addComment("On missing memory", to: "no-such-memory"))

        XCTAssertFalse(session.actions.deleteComment(id: partnerComment.id), "never deletes the partner's comment")
        XCTAssertTrue(session.actions.deleteComment(id: root.id))
        XCTAssertEqual(session.actions.commentCount(for: memoryID), 2)
    }

    // MARK: Favorites

    func testTogglingFavoritePersistsLocally() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let photoID = "D0028"

        XCTAssertFalse(session.actions.isFavorite(photoID: photoID))
        XCTAssertEqual(session.actions.toggleFavorite(for: photoID), true)
        XCTAssertTrue(session.actions.isFavorite(photoID: photoID))

        let storedOn: Favorite? = try Favorite.lookup(mediaID: photoID, accountID: MomentsAccount.localID, in: session.container.mainContext)
        XCTAssertEqual(storedOn?.isFavorite, true)

        XCTAssertEqual(session.actions.toggleFavorite(for: photoID), false)
        XCTAssertFalse(session.actions.isFavorite(photoID: photoID))

        let storedOff: Favorite? = try Favorite.lookup(mediaID: photoID, accountID: MomentsAccount.localID, in: session.container.mainContext)
        XCTAssertEqual(storedOff?.isFavorite, false)

        XCTAssertNil(session.actions.toggleFavorite(for: "no-such-photo"))
    }

    func testBatchSetFavoritesSavesInOnePassAndClearsFoldedCopies() async throws {
        var saveEvents: [(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>)] = []
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, deleted in
                saveEvents.append((saved, deleted))
            }
        )
        let ids: [String] = ["D0028", "D0029", "D0030"]
        let beforeRev: Int = session.actions.favoritesRevision

        XCTAssertTrue(session.actions.setFavorites(true, for: ids))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 1, "batch favorite bumps revision once")
        XCTAssertEqual(saveEvents.count, 1, "batch favorite notifies sync once")
        XCTAssertEqual(
            saveEvents[0].saved,
            Set(ids.map { SyncRecordKey(.favorite, Favorite.recordID(mediaID: $0, accountID: MomentsAccount.localID)) })
        )
        XCTAssertTrue(saveEvents[0].deleted.isEmpty)
        for id in ids {
            XCTAssertTrue(session.actions.isFavorite(photoID: id))
        }

        // Re-applying the same state is a no-op with zero extra saves.
        XCTAssertTrue(session.actions.setFavorites(true, for: ids))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 1)
        XCTAssertEqual(saveEvents.count, 1)

        // Clearing with folded copies clears every listed counterpart in one pass.
        XCTAssertTrue(session.actions.setFavorites(
            false,
            for: ["D0028"],
            foldedIDsByPhoto: ["D0028": ["D0028", "D0029"]]
        ))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 2)
        XCTAssertEqual(saveEvents.count, 2)
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0028"))
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0029"))
        XCTAssertTrue(session.actions.isFavorite(photoID: "D0030"))
    }

    func testBatchSetFavoritesMatchesSingleEdgeCasesAndFlushesSyncOnRetry() async throws {
        var saveEvents: [(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>)] = []
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, deleted in
                saveEvents.append((saved, deleted))
            }
        )
        defer {
            SaveProblems.guard.injectFailure = nil
            SaveProblems.guard.retryFailed()
            SaveProblems.shared.refresh()
        }

        // 1. All-missing IDs return false, matching single setFavorite.
        XCTAssertFalse(session.actions.setFavorite(true, for: "no-such-photo"))
        XCTAssertFalse(session.actions.setFavorites(true, for: ["no-such-photo"]))
        XCTAssertTrue(saveEvents.isEmpty)

        // 2. Empty folded array falls back to the primary photo ID when unfavoriting.
        XCTAssertTrue(session.actions.setFavorites(true, for: ["D0028"]))
        XCTAssertTrue(session.actions.isFavorite(photoID: "D0028"))
        XCTAssertTrue(session.actions.setFavorites(false, for: ["D0028"], foldedIDsByPhoto: ["D0028": []]))
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0028"))

        // 3. When a folded counterpart is already favorited, batch favorite skips duplicate primary write.
        XCTAssertTrue(session.actions.setFavorites(true, for: ["D0029"]))
        let eventsBeforeFolded: Int = saveEvents.count
        XCTAssertTrue(session.actions.setFavorites(
            true,
            for: ["D0028"],
            foldedIDsByPhoto: ["D0028": ["D0028", "D0029"]]
        ))
        XCTAssertEqual(saveEvents.count, eventsBeforeFolded, "already-favorited folded counterpart avoids duplicate primary record")
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0028"))
        XCTAssertTrue(session.actions.isFavorite(photoID: "D0029"))

        // 4. Failed save followed by SaveProblems retry flushes deferred onLocalSave and bumps revision.
        let injectedError = NSError(domain: NSCocoaErrorDomain, code: 134030)
        let revBeforeFail: Int = session.actions.favoritesRevision
        let eventsBeforeFail: Int = saveEvents.count
        SaveProblems.guard.injectFailure = { _ in injectedError }
        XCTAssertFalse(session.actions.setFavorites(true, for: ["D0030"]))
        XCTAssertEqual(session.actions.favoritesRevision, revBeforeFail)
        XCTAssertEqual(saveEvents.count, eventsBeforeFail)

        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(SaveProblems.guard.retryFailed())
        XCTAssertEqual(session.actions.favoritesRevision, revBeforeFail + 1)
        XCTAssertEqual(saveEvents.count, eventsBeforeFail + 1)
        XCTAssertEqual(
            saveEvents.last?.saved,
            [SyncRecordKey(.favorite, Favorite.recordID(mediaID: "D0030", accountID: MomentsAccount.localID))]
        )
        XCTAssertTrue(session.actions.isFavorite(photoID: "D0030"))
    }

    /// R2-M2 regression: after a failed favorite save on `mainContext`, saving
    /// an unrelated background `ModelContext` on the same container must NOT
    /// drain `pendingRetryFavoriteKeys` or emit `onLocalSave` before `mainContext`
    /// actually persists; once `retryFailed()` writes to SQLite, `onLocalSave`
    /// fires exactly once (and a redundant retry does not duplicate it).
    func testBackgroundContextSaveDoesNotPrematurelyDrainPendingRetryFavorites() async throws {
        var saveEvents: [(saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>)] = []
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, deleted in
                saveEvents.append((saved, deleted))
            }
        )
        defer {
            SaveProblems.guard.injectFailure = nil
            SaveProblems.guard.retryFailed()
            SaveProblems.shared.refresh()
        }

        let injectedError = NSError(domain: NSCocoaErrorDomain, code: 134030)
        let revBefore: Int = session.actions.favoritesRevision
        SaveProblems.guard.injectFailure = { _ in injectedError }
        XCTAssertFalse(session.actions.setFavorites(true, for: ["D0030"]))
        XCTAssertTrue(session.container.mainContext.hasChanges)
        XCTAssertEqual(saveEvents.count, 0)
        XCTAssertEqual(session.actions.favoritesRevision, revBefore)

        // Clear failure injection and save an unrelated background context on the same container.
        SaveProblems.guard.injectFailure = nil
        let bgContext = ModelContext(session.container)
        bgContext.insert(LocalDecision(key: "r2m2.bg.probe", value: Data([1])))
        try bgContext.save()

        // Main context still has unsaved Favorite changes; sync must NOT have fired yet.
        XCTAssertTrue(session.container.mainContext.hasChanges)
        let readerBeforeRetry = ModelContext(session.container)
        let persistedBefore: Favorite? = try Favorite.lookup(
            mediaID: "D0030",
            accountID: MomentsAccount.localID,
            in: readerBeforeRetry
        )
        XCTAssertNil(persistedBefore, "failed favorite must still be unpersisted in SQLite after unrelated bg save")
        XCTAssertEqual(saveEvents.count, 0, "background ModelContext save must not prematurely emit onLocalSave")
        XCTAssertEqual(session.actions.favoritesRevision, revBefore)

        // Now retry persists mainContext to SQLite and flushes onLocalSave exactly once.
        XCTAssertTrue(SaveProblems.guard.retryFailed())
        XCTAssertFalse(session.container.mainContext.hasChanges)
        let readerAfterRetry = ModelContext(session.container)
        let persistedAfter: Favorite? = try Favorite.lookup(
            mediaID: "D0030",
            accountID: MomentsAccount.localID,
            in: readerAfterRetry
        )
        XCTAssertEqual(persistedAfter?.isFavorite, true)
        XCTAssertEqual(saveEvents.count, 1, "retry persist must emit onLocalSave once")
        XCTAssertEqual(
            saveEvents[0].saved,
            [SyncRecordKey(.favorite, Favorite.recordID(mediaID: "D0030", accountID: MomentsAccount.localID))]
        )
        XCTAssertEqual(session.actions.favoritesRevision, revBefore + 1)

        // Second retry is a no-op with zero duplicate sync notifications.
        XCTAssertTrue(SaveProblems.guard.retryFailed())
        XCTAssertEqual(saveEvents.count, 1)
    }

    // MARK: Helpers

    private func ownMemory(for photoID: String, in session: PhoneSession) throws -> Memory? {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        return try session.container.mainContext.fetch(descriptor).first?.ownMemory
    }

    private func built(_ session: PhoneSession) async -> Bool {
        await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}

/// Captures words handed to `PhotoNoteService` without calling any model.
private final class RecordingOrganizer: NoteOrganizing, @unchecked Sendable {
    let label = "test-recording"
    private let lock = NSLock()
    private var texts: [String] = []

    var received: [String] {
        lock.lock()
        defer { lock.unlock() }
        return texts
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        record(context.noteText)
        return NoteOrganizerResult()
    }

    private func record(_ text: String) {
        lock.lock()
        texts.append(text)
        lock.unlock()
    }
}

/// Deterministic scripted organizer for testing offline queueing, failure reasons,
/// retries, and non-blocking slow requests.
private final class ScriptedPhoneOrganizer: NoteOrganizing, @unchecked Sendable {
    let label = "test-scripted"
    private let lock = NSLock()
    private var outcomes: [Result<NoteOrganizerResult, AIFailure>]
    private let delay: Duration
    private var attemptCount = 0

    init(outcomes: [Result<NoteOrganizerResult, AIFailure>], delay: Duration = .zero) {
        self.outcomes = outcomes
        self.delay = delay
    }

    var attempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return attemptCount
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        if delay > .zero {
            try? await Task.sleep(for: delay)
        }
        let next: Result<NoteOrganizerResult, AIFailure> = popOutcome()
        return try next.get()
    }

    private func popOutcome() -> Result<NoteOrganizerResult, AIFailure> {
        lock.lock()
        defer { lock.unlock() }
        attemptCount += 1
        if outcomes.count > 1 {
            return outcomes.removeFirst()
        }
        return outcomes.first ?? .success(NoteOrganizerResult())
    }
}
