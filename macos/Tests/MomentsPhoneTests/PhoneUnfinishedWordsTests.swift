import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// The iPhone's writing box: autosaved words stay on this phone until the
/// person is done, by every way out (`UnfinishedWords`, `WritingBox`).
@MainActor
final class PhoneUnfinishedWordsTests: XCTestCase {
    private var wasEnabled = false
    private var session: PhoneSession!
    private var deleted = Set<SyncRecordKey>()
    /// A photo with a memory, and one without.
    private let written = "D0031"
    private let blank = "D0028"

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        deleted = []
        session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { [weak self] (_: Set<SyncRecordKey>, gone: Set<SyncRecordKey>) in self?.deleted.formUnion(gone) }
        )
    }

    override func tearDown() async throws {
        session = nil
        PhotoReplica.isEnabled = wasEnabled
    }

    private func memory(_ photoID: String) throws -> Memory? {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        return try session.container.mainContext.fetch(descriptor).first?.ownMemory
    }

    /// The person types and pauses.
    private func pause(with text: String, on photoID: String) {
        session.actions.updateDraft(text, for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
    }

    private func isHeld(_ memory: Memory) -> Bool {
        UnfinishedWords.shared.holds(SyncRecordKey(.memory, memory.id))
    }

    /// The words come from a device whose clock is ahead of this phone's.
    func testWordsWrittenOverLaterOnesAreLaterStill() throws {
        let own: Memory = try XCTUnwrap(memory(written))
        let ahead = Date(timeIntervalSinceNow: 3_600)
        own.updatedAt = ahead
        try session.container.mainContext.save()
        pause(with: "Written here", on: written)
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertEqual(try memory(written)?.text, "Written here")
        XCTAssertGreaterThan(try XCTUnwrap(memory(written)).updatedAt, ahead)
    }

    func testAPauseKeepsTheWordsHereAndLeavingLetsThemGo() throws {
        for photoID in [blank, written] {
            pause(with: "Half a sen", on: photoID)
            let own: Memory = try XCTUnwrap(memory(photoID))
            XCTAssertEqual(own.text, "Half a sen")
            XCTAssertTrue(isHeld(own))
            for version in own.revisions {
                XCTAssertTrue(UnfinishedWords.shared.holds(SyncRecordKey(.memoryRevision, version.id)))
            }
            XCTAssertTrue(session.actions.leaveWriting(for: photoID))
            XCTAssertFalse(isHeld(own))
        }
    }

    /// A Recent draft written on another device, for a photo whose box may be open here.
    private func draftArrives(_ text: String, for photoID: String) throws {
        let cloudID = "cloud-\(UUID().uuidString)"
        XCTAssertEqual(
            session.actions.saveRecentLocalPhotoDraft(text, localIdentifier: "local-\(photoID)", cloudIdentifier: cloudID),
            .savedSyncedDraft(cloudID: cloudID)
        )
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        let item: MediaItem = try XCTUnwrap(session.container.mainContext.fetch(descriptor).first)
        item.photosCloudIdentifier = cloudID
        try session.container.mainContext.save()
        XCTAssertEqual(session.actions.reconcilePendingRecentDrafts(), [photoID])
    }

    /// The half sentence kept as an earlier version waits for the box too.
    func testARecentDraftThatArrivesMeanwhileDoesNotLetTheWordsGo() throws {
        pause(with: "Half a sen", on: blank)
        let own: Memory = try XCTUnwrap(memory(blank))
        try draftArrives("From the other phone.", for: blank)

        let version: MemoryRevision = try XCTUnwrap(own.revisions.first { $0.reason == "recent-draft-merge" })
        XCTAssertEqual(version.text, "Half a sen")
        XCTAssertTrue(isHeld(own))
        XCTAssertTrue(UnfinishedWords.shared.holds(SyncRecordKey(.memoryRevision, version.id)))

        XCTAssertTrue(session.actions.leaveWriting(for: blank))
        XCTAssertFalse(UnfinishedWords.shared.holds(SyncRecordKey(.memoryRevision, version.id)))
        XCTAssertTrue(([own.text] + own.revisions.map(\.text)).contains { $0.contains("From the other phone.") })
    }

    /// Sent only to Daily after such a draft arrived: no trace of the remark
    /// stays in the chapter, and the draft and the earlier words do. Also with
    /// one more pause after it, and after a moment in the background.
    func testDailyOnlyWordsLeaveWithoutTheDraftThatArrivedMeanwhile() throws {
        for photoID in [written, blank] {
            for (index, goesOn) in ["", "pause", "background"].enumerated() {
                let before: String? = try memory(photoID)?.text
                let draft = "From the other phone, \(index)."
                pause(with: "Only for a circle", on: photoID)
                if goesOn == "background" {
                    session.actions.flushAllDrafts()
                    pause(with: "Only for a circle, still", on: photoID)
                }
                try draftArrives(draft, for: photoID)
                if goesOn == "pause" { pause(with: "Only for a circle, really", on: photoID) }
                session.actions.discardWritingForDailyQuickSend(for: photoID)

                let own: Memory = try XCTUnwrap(memory(photoID))
                XCTAssertEqual(own.text, before.map { $0 + "\n\n" + draft } ?? draft, "\(photoID) \(goesOn)")
                XCTAssertFalse(own.revisions.contains { $0.text.contains("Only for a circle") }, "\(photoID) \(goesOn)")
                XCTAssertFalse(isHeld(own))
            }
        }
    }

    /// After such a draft arrived the box is left empty, or as it was found:
    /// what was typed is gone everywhere, and the unseen draft stays.
    func testADraftThatArrivedOutlivesABoxLeftEmptyOrAsItWas() throws {
        var number = 0
        for photoID in [written, blank] {
            for inBackground in [false, true] {
                for pausesAtTheEnd in [false, true] {
                    for isEmptied in [true, false] {
                        number += 1
                        let before: String? = try memory(photoID)?.text
                        let draft = "From the other phone, number \(number)."
                        pause(with: "Second thoughts", on: photoID)
                        if inBackground {
                            session.actions.flushAllDrafts()
                            pause(with: "Second thoughts, still", on: photoID)
                        }
                        try draftArrives(draft, for: photoID)
                        let last: String = isEmptied ? "" : before ?? ""
                        session.actions.updateDraft(last, for: photoID)
                        if pausesAtTheEnd { XCTAssertTrue(session.actions.saveDraft(for: photoID)) }
                        XCTAssertTrue(session.actions.leaveWriting(for: photoID))

                        let own: Memory = try XCTUnwrap(memory(photoID))
                        let what = "\(photoID) \(inBackground) \(pausesAtTheEnd) \(isEmptied)"
                        XCTAssertEqual(own.text, before.map { $0 + "\n\n" + draft } ?? draft, what)
                        XCTAssertFalse(own.revisions.contains { $0.text.contains("Second thoughts") }, what)
                        XCTAssertFalse(isHeld(own))
                    }
                }
            }
        }
    }

    /// The open box said the draft's words already: sent only to Daily, the
    /// box's words go and the draft stays.
    func testADraftTheBoxHadAlreadyStaysWhenItsWordsAreTakenBack() throws {
        for photoID in [written, blank] {
            for (draft, typed) in [("Sunset", "Sunset"), ("Harbour", "Harbour at night")] {
                let before: String? = try memory(photoID)?.text
                pause(with: typed, on: photoID)
                try draftArrives(draft, for: photoID)
                session.actions.discardWritingForDailyQuickSend(for: photoID)
                XCTAssertEqual(try memory(photoID)?.text, before.map { $0 + "\n\n" + draft } ?? draft)
            }
        }
    }

    /// The same draft, then the box's words are rewritten and the box is left:
    /// an earlier version still has the draft's words.
    func testADraftTheBoxHadAlreadyOutlivesARewrite() throws {
        for photoID in [written, blank] {
            for inBackground in [false, true] {
                let draft = "Harbour \(inBackground)"
                pause(with: draft + " at night", on: photoID)
                if inBackground { session.actions.flushAllDrafts() }
                try draftArrives(draft, for: photoID)
                pause(with: "Dinner", on: photoID)
                session.actions.updateDraft("Dinner, \(inBackground)", for: photoID)
                XCTAssertTrue(session.actions.leaveWriting(for: photoID))

                let own: Memory = try XCTUnwrap(memory(photoID))
                XCTAssertEqual(own.text, "Dinner, \(inBackground)")
                XCTAssertEqual(own.revisions.filter { $0.text.contains(draft) }.count, 1)
                XCTAssertFalse(own.revisions.contains { $0.text == "Dinner" })
            }
        }
    }

    /// Typed and taken back again: nothing is saved on leaving, but the
    /// pause before it still waits for that.
    func testLeavingWithoutAChangeLetsGoToo() throws {
        let before: String = try XCTUnwrap(memory(written)?.text)
        pause(with: before + " and", on: written)
        pause(with: before, on: written)
        let own: Memory = try XCTUnwrap(memory(written))
        XCTAssertTrue(isHeld(own))
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertFalse(isHeld(own))
    }

    func testTheBackgroundCountsAsFinishedUntilTypingGoesOn() throws {
        pause(with: "Half a sen", on: blank)
        let own: Memory = try XCTUnwrap(memory(blank))
        session.actions.flushAllDrafts()
        XCTAssertFalse(isHeld(own))
        pause(with: "Half a sentence", on: blank)
        XCTAssertTrue(isHeld(own))
        // The first words may be with the partner: a pause does not delete them.
        pause(with: "", on: blank)
        XCTAssertEqual(try memory(blank)?.text, "Half a sen")
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(session.actions.leaveWriting(for: blank))
        XCTAssertNil(try memory(blank))
        XCTAssertEqual(deleted, [SyncRecordKey(.memory, own.id)])
    }

    func testAnEmptiedBoxDeletesOnlyWhenItIsLeft() throws {
        let own: Memory = try XCTUnwrap(memory(written))
        let key = SyncRecordKey(.memory, own.id)
        let before: String = own.text
        pause(with: "Somethi", on: written)
        pause(with: "", on: written)
        XCTAssertEqual(try memory(written)?.text, before)
        XCTAssertEqual(session.actions.memoryText(for: written), "", "the box stays empty")
        XCTAssertFalse(deleted.contains(key))
        pause(with: "New", on: written)
        XCTAssertEqual(try memory(written)?.text, "New")
        pause(with: " ", on: written)
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertNil(try memory(written))
        XCTAssertTrue(deleted.contains(key))
    }

    func testAMemoryBegunAndEmptiedInOneSittingIsGoneAtOnce() throws {
        pause(with: "Nothing for any", on: blank)
        pause(with: "", on: blank)
        XCTAssertNil(try memory(blank))
        XCTAssertTrue(session.actions.leaveWriting(for: blank))
        XCTAssertNil(try memory(blank))
    }

    /// Words meant only for Daily were in the library for a moment. They are
    /// let go only when they are out of it again.
    func testDailyOnlyWordsAreOutOfTheLibraryBeforeTheyAreLetGo() throws {
        let own: Memory = try XCTUnwrap(memory(written))
        let before: String = own.text
        pause(with: "Only for a circle", on: written)
        XCTAssertTrue(isHeld(own))
        var textWhenLetGo: String?
        let observer = NotificationCenter.default.addObserver(forName: UnfinishedWords.released, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { textWhenLetGo = own.text }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        session.actions.discardWritingForDailyQuickSend(for: written)
        XCTAssertEqual(textWhenLetGo, before)
        XCTAssertFalse(isHeld(own))
    }

    /// The box is empty and a newer version comes from the Mac, for a memory
    /// that was there before and for one begun and emptied in this sitting.
    func testNewerWordsFromElsewhereSurviveAnEmptyBox() throws {
        let context: ModelContext = session.container.mainContext
        let own: Memory = try XCTUnwrap(memory(written))
        pause(with: "", on: written)
        own.text = "Finished on the Mac"
        own.updatedAt = .now
        own.revision += 1
        try context.save()
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertEqual(try memory(written)?.text, "Finished on the Mac")

        pause(with: "Begun he", on: blank)
        pause(with: "", on: blank)
        let photoID: String = blank
        let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first)
        context.insert(Memory(text: "From the Mac", author: .me, authorAccountID: MomentsAccount.localID, updatedBy: MomentsAccount.localID, mediaItem: item))
        try context.save()
        XCTAssertTrue(session.actions.leaveWriting(for: blank))
        XCTAssertEqual(try memory(blank)?.text, "From the Mac")
        XCTAssertFalse(deleted.contains(SyncRecordKey(.memory, own.id)))
    }

    /// Newer words came before the first key, so the box showed them: clearing
    /// it deletes them, also where there was no memory when the page opened.
    func testNewerWordsThePersonSawAndClearedAreDeleted() throws {
        let context: ModelContext = session.container.mainContext
        session.actions.beginWriting(for: written)
        let own: Memory = try XCTUnwrap(memory(written))
        own.text = "Finished on the Mac"
        own.updatedAt = .now
        own.revision += 1
        session.actions.beginWriting(for: blank)
        let photoID: String = blank
        let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first)
        context.insert(Memory(text: "From the Mac", author: .me, authorAccountID: MomentsAccount.localID, updatedBy: MomentsAccount.localID, mediaItem: item))
        try context.save()
        for photo in [written, blank] {
            XCTAssertTrue(session.actions.memoryText(for: photo).hasSuffix("the Mac"))
            pause(with: "", on: photo)
            XCTAssertNotNil(try memory(photo))
            XCTAssertTrue(session.actions.leaveWriting(for: photo))
            XCTAssertNil(try memory(photo))
        }
    }

    /// Words that counted as finished meanwhile were the start of a daily-only
    /// remark: the send takes back all of them, not only the last stretch.
    func testADailyOnlySendTakesBackWordsThatWentOutMeanwhile() throws {
        let own: Memory = try XCTUnwrap(memory(written))
        let before: String = own.text
        let versions: Int = own.revisions.count
        for photoID in [written, blank] {
            pause(with: "Only for", on: photoID)
            session.actions.flushAllDrafts()
            pause(with: "Only for a circle", on: photoID)
            UnfinishedWords.shared.leaveAll()
            pause(with: "Only for a circle!", on: photoID)
            session.actions.discardWritingForDailyQuickSend(for: photoID)
        }
        XCTAssertEqual(try memory(written)?.text, before)
        XCTAssertEqual(try memory(written)?.revisions.count, versions)
        XCTAssertNil(try memory(blank))
    }

    /// Newer words came between clearing the box and the pause. However often
    /// it pauses, leaving does not delete what the person never saw.
    func testWordsThatCameBeforeTheEmptyPauseStay() throws {
        let own: Memory = try XCTUnwrap(memory(written))
        session.actions.updateDraft("", for: written)
        own.text = "Finished on the Mac"
        own.updatedAt = .now
        own.revision += 1
        try session.container.mainContext.save()
        XCTAssertTrue(session.actions.saveDraft(for: written))
        session.actions.flushAllDrafts()
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertEqual(try memory(written)?.text, "Finished on the Mac")
        XCTAssertTrue(deleted.isEmpty)
    }

    /// A pause wrote over newer words that the draft hid. Emptying the box
    /// gives them back, with or without a pause in between.
    func testUnseenWordsThatAPauseWroteOverComeBack() throws {
        let context: ModelContext = session.container.mainContext
        for pausesEmpty in [false, true] {
            for photoID in [written, blank] {
                session.actions.updateDraft("Remar", for: photoID)
                if let own = try memory(photoID) {
                    own.text = "Finished on the Mac"
                    own.updatedAt = .now
                    own.revision += 1
                } else {
                    let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first)
                    context.insert(Memory(text: "Finished on the Mac", author: .me, authorAccountID: MomentsAccount.localID, updatedBy: MomentsAccount.localID, mediaItem: item))
                }
                try context.save()
                pause(with: "Remark", on: photoID)
                session.actions.updateDraft("", for: photoID)
                if pausesEmpty { XCTAssertTrue(session.actions.saveDraft(for: photoID)) }
                XCTAssertTrue(session.actions.leaveWriting(for: photoID))
                XCTAssertEqual(try memory(photoID)?.text, "Finished on the Mac")
                // Seen now, so clearing it deletes it.
                pause(with: "", on: photoID)
                XCTAssertTrue(session.actions.leaveWriting(for: photoID))
                XCTAssertNil(try memory(photoID))
            }
        }
    }

    /// Words already with the partner are taken back while the disk is full:
    /// they are held, and sync hears of the deletion once the disk took it.
    func testADeletionTheDiskRefusedIsReportedLater() throws {
        defer { SaveProblems.guard.injectFailure = nil }
        let refused = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        for (isDailyOnly, typesOn) in [(true, false), (true, true), (false, false)] {
            deleted = []
            pause(with: "Only for", on: blank)
            let key = SyncRecordKey(.memory, try XCTUnwrap(memory(blank)).id)
            if isDailyOnly { session.actions.flushAllDrafts() }
            if typesOn { session.actions.updateDraft("Only for a", for: blank) }
            SaveProblems.guard.injectFailure = { _ in refused }
            if isDailyOnly {
                session.actions.discardWritingForDailyQuickSend(for: blank)
            } else {
                session.actions.updateDraft("", for: blank)
                XCTAssertFalse(session.actions.saveDraft(for: blank))
                XCTAssertTrue(session.actions.leaveWriting(for: blank))
            }
            XCTAssertTrue(UnfinishedWords.shared.holds(key), "the disk still has the words")
            XCTAssertTrue(deleted.isEmpty)
            SaveProblems.guard.injectFailure = nil
            XCTAssertTrue(session.container.mainContext.saveOrReport())
            XCTAssertEqual(deleted, [key])
            XCTAssertFalse(UnfinishedWords.shared.holds(key))
            XCTAssertNil(try memory(blank))
        }
    }

    /// Recent writes a library photo's words through the same sitting. Its box
    /// is emptied and left, with and without words and pauses before that.
    func testAnEmptiedRecentBoxOfALibraryPhotoIsHeldUntilItIsLeft() throws {
        func save(_ text: String, on photoID: String, _ stage: RecentDraftStage, openedWith: String) {
            session.actions.saveRecentLocalPhotoDraft(text, localIdentifier: "recent-\(photoID)", cloudIdentifier: nil, stage: stage, openedWith: openedWith)
        }
        let context: ModelContext = session.container.mainContext
        for photoID in [written, blank] {
            let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first)
            item.photosLocalIdentifier = "recent-\(photoID)"
        }
        try context.save()
        let before: String = try XCTUnwrap(memory(written)?.text)

        // Newer words from the Mac, written over by a pause, come back.
        save("Remar", on: written, .pause, openedWith: before)
        let own: Memory = try XCTUnwrap(memory(written))
        XCTAssertTrue(isHeld(own))
        own.text = "Finished on the Mac"
        own.updatedAt = .now
        own.revision += 1
        try context.save()
        save("Remark", on: written, .pause, openedWith: before)
        save("", on: written, .finished, openedWith: before)
        XCTAssertEqual(try memory(written)?.text, "Finished on the Mac")
        XCTAssertFalse(isHeld(own))

        // Words the box showed are deleted, but only when it is left.
        save("Finished on the Mac, and", on: written, .pause, openedWith: "Finished on the Mac")
        save("", on: written, .pause, openedWith: "Finished on the Mac")
        XCTAssertEqual(try memory(written)?.text, "Finished on the Mac")
        XCTAssertTrue(isHeld(own))
        XCTAssertFalse(deleted.contains(SyncRecordKey(.memory, own.id)))
        save("", on: written, .finished, openedWith: "Finished on the Mac")
        XCTAssertNil(try memory(written))
        XCTAssertTrue(deleted.contains(SyncRecordKey(.memory, own.id)))

        // Without a memory, also when the words went out in the background.
        for goesToTheBackground in [false, true] {
            save("Half a sen", on: blank, .pause, openedWith: "")
            let begun: Memory = try XCTUnwrap(memory(blank))
            XCTAssertTrue(isHeld(begun))
            if goesToTheBackground { session.actions.flushAllDrafts() }
            save("", on: blank, .finished, openedWith: "")
            XCTAssertNil(try memory(blank))
            XCTAssertTrue(deleted.contains(SyncRecordKey(.memory, begun.id)))
            XCTAssertFalse(isHeld(begun))
        }
    }

    /// The disk refuses to take daily-only words out again, or refused them in
    /// the first place: they wait, and never reach the chapter.
    func testDailyOnlyWordsNeverGoWhenTheDiskRefuses() throws {
        defer { SaveProblems.guard.injectFailure = nil }
        let refused = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        let own: Memory = try XCTUnwrap(memory(written))
        let before: String = own.text

        pause(with: "Only for a circle", on: written)
        SaveProblems.guard.injectFailure = { _ in refused }
        session.actions.discardWritingForDailyQuickSend(for: written)
        UnfinishedWords.shared.leaveAll()
        XCTAssertTrue(isHeld(own))
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(session.container.mainContext.saveOrReport())
        XCTAssertFalse(isHeld(own))
        XCTAssertEqual(try memory(written)?.text, before)

        SaveProblems.guard.injectFailure = { _ in refused }
        session.actions.updateDraft("Only for a circle", for: written)
        XCTAssertFalse(session.actions.saveDraft(for: written))
        SaveProblems.guard.injectFailure = nil
        session.actions.discardWritingForDailyQuickSend(for: written)
        XCTAssertEqual(try memory(written)?.text, before)
    }
}
