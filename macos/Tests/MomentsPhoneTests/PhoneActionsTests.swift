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
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters)
        let ids: [String] = ["D0028", "D0029", "D0030"]
        let beforeRev: Int = session.actions.favoritesRevision

        XCTAssertTrue(session.actions.setFavorites(true, for: ids))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 1, "batch favorite bumps revision once")
        for id in ids {
            XCTAssertTrue(session.actions.isFavorite(photoID: id))
        }

        // Re-applying the same state is a no-op with zero extra saves.
        XCTAssertTrue(session.actions.setFavorites(true, for: ids))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 1)

        // Clearing with folded copies clears every listed counterpart in one pass.
        XCTAssertTrue(session.actions.setFavorites(
            false,
            for: ["D0028"],
            foldedIDsByPhoto: ["D0028": ["D0028", "D0029"]]
        ))
        XCTAssertEqual(session.actions.favoritesRevision, beforeRev + 2)
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0028"))
        XCTAssertFalse(session.actions.isFavorite(photoID: "D0029"))
        XCTAssertTrue(session.actions.isFavorite(photoID: "D0030"))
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
