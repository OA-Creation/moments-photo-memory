import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Words whose photo is not in the library: not there yet (a paused Recent
/// draft), or not any more (its owner stopped sharing it while the box was
/// open).
@MainActor
final class PhoneWordsWithoutPhotoTests: XCTestCase {
    private var wasEnabled = false
    private var session: PhoneSession!
    private var saved = Set<SyncRecordKey>()
    private var deleted = Set<SyncRecordKey>()
    private let localID = "recent-new"
    private let cloudID = "cloud-new"

    override func setUp() async throws {
        wasEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        try openSession()
    }

    override func tearDown() async throws {
        SaveProblems.guard.injectFailure = nil
        session = nil
        PhotoReplica.isEnabled = wasEnabled
    }

    private func openSession() throws {
        saved = []
        deleted = []
        session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { [weak self] (kept: Set<SyncRecordKey>, gone: Set<SyncRecordKey>) in
                self?.saved.formUnion(kept)
                self?.deleted.formUnion(gone)
            }
        )
    }

    private var context: ModelContext { session.container.mainContext }

    @discardableResult
    private func save(_ text: String, _ stage: RecentDraftStage, openedWith: String = "") -> RecentDraftSaveOutcome {
        session.actions.saveRecentLocalPhotoDraft(
            text, localIdentifier: localID, cloudIdentifier: cloudID, stage: stage, openedWith: openedWith
        )
    }

    /// The Mac imported the photo, and sync brought it here.
    private func photoArrives() throws -> MediaItem {
        let item = MediaItem(id: "imported", kind: .photo, source: .file, photosCloudIdentifier: cloudID)
        item.sourceRaw = SyncModelCoding.sharedSourceRaw
        item.ownerAccountID = MomentsAccount.localID
        context.insert(item)
        try context.save()
        return item
    }

    /// Both ways a waiting draft becomes the photo's memory.
    private func mergeDrafts() throws {
        XCTAssertEqual(try PreImportDraftSync.mergePreImportDraftsIfNeeded(in: context).count, 0)
        try context.save()
        XCTAssertEqual(session.actions.reconcilePendingRecentDrafts(), [])
    }

    /// The draft's records: the decision and the row that mirrors it.
    private func draftKeys() throws -> [SyncRecordKey] {
        let key: String = RecentSyncKeys.draftKey(forCloudID: cloudID)
        let rows: [CollectionMemory] = try context.fetch(FetchDescriptor<CollectionMemory>()).filter { $0.scopeKey == key }
        let decisions: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>()).filter { $0.key == key }
        return rows.map { SyncRecordKey(.collectionMemory, $0.id) }
            + decisions.map { SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: $0.key)) }
    }

    private func isHeld(_ keys: [SyncRecordKey]) -> Bool {
        keys.allSatisfy { UnfinishedWords.shared.holds($0) }
    }

    /// Every word the library holds, in memories, versions and drafts.
    private func everyWord() throws -> [String] {
        let memories: [String] = try context.fetch(FetchDescriptor<Memory>()).map(\.text)
        let versions: [String] = try context.fetch(FetchDescriptor<MemoryRevision>()).map(\.text)
        let drafts: [String] = try context.fetch(FetchDescriptor<CollectionMemory>()).map(\.text)
        return memories + versions + drafts + [session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID)]
    }

    // MARK: Not in the library yet

    func testAPausedRecentDraftStaysHereUntilTheBoxIsLeft() throws {
        save("Half a sen", .pause)
        XCTAssertEqual(try draftKeys().count, 2, "kept on this iPhone")
        XCTAssertTrue(isHeld(try draftKeys()))
        save("Half a sentence, and", .pause)
        XCTAssertTrue(isHeld(try draftKeys()))

        save("Half a sentence, and the rest.", .finished)
        XCTAssertEqual(try draftKeys().count, 2)
        XCTAssertFalse(try draftKeys().contains { UnfinishedWords.shared.holds($0) })
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID), "Half a sentence, and the rest.")
    }

    /// The photo is imported while the box is open: half a sentence never
    /// becomes its memory, nor an earlier version of it. With and without one
    /// more pause after that.
    func testHalfASentenceIsNotMergedIntoAPhotoThatArrivesMeanwhile() throws {
        for pausesAgain in [false, true] {
            try openSession()
            save("Half a sen", .pause)
            let item: MediaItem = try photoArrives()
            try mergeDrafts()
            XCTAssertNil(item.ownMemory)
            XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID), "Half a sen", "nothing is lost")

            if pausesAgain {
                save("Half a sentence, a", .pause)
                let own: Memory = try XCTUnwrap(item.ownMemory)
                XCTAssertTrue(isHeld([SyncRecordKey(.memory, own.id)]))
            }
            save("Half a sentence, and the rest.", .finished)
            let own: Memory = try XCTUnwrap(item.ownMemory)
            XCTAssertEqual(own.text, "Half a sentence, and the rest.")
            XCTAssertEqual(own.revisions.map(\.text), [])
            XCTAssertFalse(isHeld([SyncRecordKey(.memory, own.id)]))
            XCTAssertTrue(saved.contains(SyncRecordKey(.memory, own.id)))
            XCTAssertEqual(try draftKeys(), [])
        }
    }

    /// Finished words still join the photo by themselves.
    func testAFinishedDraftJoinsThePhotoThatArrives() throws {
        save("By the ri", .pause)
        save("By the river", .finished)
        let item: MediaItem = try photoArrives()
        XCTAssertEqual(session.actions.reconcilePendingRecentDrafts(), [item.id])
        XCTAssertEqual(item.ownMemory?.text, "By the river")
    }

    /// Sent to Daily only, before or after the photo arrived: the remark is
    /// nowhere, and finished words that waited for the photo are on it.
    func testADailyOnlyRemarkNeverReachesAPhotoThatArrives() throws {
        for waiting in ["", "By the river"] {
            for (arrivesFirst, pausesAgain) in [(true, false), (true, true), (false, false)] {
                try openSession()
                if !waiting.isEmpty { save(waiting, .finished) }
                save("Only for the circle", .pause, openedWith: waiting)
                var item: MediaItem?
                if arrivesFirst {
                    item = try photoArrives()
                    try mergeDrafts()
                    if pausesAgain { save("Only for the circle, really", .pause, openedWith: waiting) }
                }
                save(waiting, .takenBack, openedWith: waiting)
                XCTAssertFalse(try everyWord().contains { $0.contains("Only for the circle") })
                if !arrivesFirst {
                    XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID), waiting)
                    item = try photoArrives()
                    session.actions.reconcilePendingRecentDrafts()
                }
                XCTAssertEqual(item?.ownMemory?.text ?? "", waiting, "arrives first: \(arrivesFirst), pauses again: \(pausesAgain)")
                XCTAssertFalse(try everyWord().contains { $0.contains("Only for the circle") })
                XCTAssertEqual(try draftKeys(), [])
            }
        }
    }

    /// The disk refuses to take the remark out again: it waits for a save.
    func testADailyOnlyRemarkWaitsWhileTheDiskRefuses() throws {
        save("Only for the circle", .pause)
        let keys: [SyncRecordKey] = try draftKeys()
        SaveProblems.guard.injectFailure = { _ in NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError) }
        save("", .takenBack)
        UnfinishedWords.shared.leaveAll()
        XCTAssertTrue(isHeld(keys))
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertFalse(keys.contains { UnfinishedWords.shared.holds($0) })
        XCTAssertFalse(try everyWord().contains("Only for the circle"))
    }

    /// The disk refuses the last save, or the system photo is gone by then:
    /// the draft does not stay behind, and nothing is held for ever.
    func testABoxLeftInTroubleLeavesNoHalfASentence() throws {
        save("Half a sen", .pause)
        let item: MediaItem = try photoArrives()
        SaveProblems.guard.injectFailure = { _ in NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError) }
        XCTAssertEqual(save("Half a sentence, whole.", .finished), .savedLocalOnly)
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertEqual(item.ownMemory?.text, "Half a sentence, whole.")
        XCTAssertEqual(try draftKeys(), [])
        XCTAssertFalse(UnfinishedWords.shared.holds(SyncRecordKey(.memory, try XCTUnwrap(item.ownMemory).id)))

        try openSession()
        save("Only for the circle", .pause)
        let keys: [SyncRecordKey] = try draftKeys()
        session.actions.saveRecentLocalPhotoDraft("", localIdentifier: localID, cloudIdentifier: nil, stage: .takenBack)
        XCTAssertEqual(try draftKeys(), [])
        XCTAssertFalse(keys.contains { UnfinishedWords.shared.holds($0) })
    }

    /// Erased after the photo came: the words wait nowhere for a relaunch.
    func testErasedWordsDoNotWaitForThePhoto() throws {
        save("Second thoughts", .pause)
        let item: MediaItem = try photoArrives()
        save("", .pause)
        XCTAssertFalse(try everyWord().contains("Second thoughts"))
        save("", .finished)
        XCTAssertNil(item.ownMemory)
    }

    /// Words from the person's other iPhone replaced the draft meanwhile.
    func testADraftFromAnotherDeviceJoinsWhenTheBoxIsLeft() throws {
        save("Half a sen", .pause)
        let item: MediaItem = try photoArrives()
        for row in try context.fetch(FetchDescriptor<LocalDecision>()) where row.key == RecentSyncKeys.draftKey(forCloudID: cloudID) {
            row.value = try XCTUnwrap(LibraryDecisions.encode("From the other phone"))
        }
        try context.save()
        save("Half a sentence, whole.", .finished)
        XCTAssertEqual(item.ownMemory?.text, "Half a sentence, whole.\n\nFrom the other phone")
        XCTAssertEqual(try draftKeys(), [])
    }

    // MARK: Not in the library any more

    /// The page turned to the person's own copy, or to the Recent photo: a
    /// send ends every sitting of the box, and sends what was typed last.
    func testASendEndsEverySittingOfItsBox() throws {
        let item: MediaItem = try XCTUnwrap(
            context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "D0028" })).first
        )
        let actions: PhoneActions = session.actions
        let isOpen: (String) -> Bool = { actions.isWriting(photoID: $0) }
        var box = BoxSittings()
        box.begin(on: "D0028")
        actions.updateDraft("Only for a circle", for: "D0028")
        box.typed(on: "D0028")
        XCTAssertTrue(actions.saveDraft(for: "D0028"))
        box.sheetOpened(on: "D0028")
        try photoLeaves(item)
        for shown in ["D0031", nil] {
            XCTAssertEqual(box.sending(shown: shown, fromSheet: true, isOpen: isOpen), "D0028")
            XCTAssertEqual(box.sending(shown: shown, fromSheet: false, isOpen: isOpen), shown, "sheet cancelled")
        }

        // Typed again on the own copy: that is sent, and both are taken back.
        actions.updateDraft("Only for a circle!", for: "D0031")
        box.typed(on: "D0031")
        XCTAssertTrue(actions.saveDraft(for: "D0031"))
        box.sheetOpened(on: "D0031")
        XCTAssertEqual(box.sending(shown: "D0031", fromSheet: true, isOpen: isOpen), "D0031")
        XCTAssertEqual(box.photoIDs, ["D0028", "D0031"])
        for id in box.photoIDs { actions.discardWritingForDailyQuickSend(for: id) }
        XCTAssertFalse(try everyWord().contains { $0.contains("Only for a circle") })
    }

    /// In Recent the keyboard drops when the photo leaves. The person did not
    /// leave the box: written again and sent, the first remark goes too.
    func testABoxThatLostItsPhotoStaysOpen() throws {
        let item: MediaItem = try XCTUnwrap(
            context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "D0028" })).first
        )
        let actions: PhoneActions = session.actions
        let isOpen: (String) -> Bool = { actions.isWriting(photoID: $0) }
        var box = BoxSittings()
        actions.updateDraft("Only for a circle", for: "D0028")
        box.typed(on: "D0028")
        XCTAssertTrue(actions.saveDraft(for: "D0028"))
        box.sheetOpened(on: "D0028")
        XCTAssertFalse(box.lostItsPhoto(isLocalOnly: false, isTypedUnderRecent: false, isOpen: isOpen))
        try photoLeaves(item)
        XCTAssertTrue(box.lostItsPhoto(isLocalOnly: true, isTypedUnderRecent: false, isOpen: isOpen))
        XCTAssertFalse(box.lostItsPhoto(isLocalOnly: true, isTypedUnderRecent: true, isOpen: isOpen))

        XCTAssertEqual(box.sending(shown: nil, fromSheet: true, isOpen: isOpen), "D0028", "sheet still open")
        box.sheetOpened(on: nil)
        XCTAssertNil(box.sending(shown: nil, fromSheet: true, isOpen: isOpen), "only what the field showed")
        for id in box.photoIDs { actions.discardWritingForDailyQuickSend(for: id) }
        XCTAssertFalse(try everyWord().contains { $0.contains("Only for a circle") })
        XCTAssertFalse(box.lostItsPhoto(isLocalOnly: true, isTypedUnderRecent: false, isOpen: isOpen))
    }

    /// The photo left, and a send went out without the first words: "two"
    /// typed afterwards, or the empty field. They leave the memory, not the phone.
    func testWordsThatDidNotGoOutAreKeptOutsideTheMemory() throws {
        let item: MediaItem = try XCTUnwrap(
            context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "D0028" })).first
        )
        let actions: PhoneActions = session.actions
        actions.updateDraft("one", for: "D0028")
        XCTAssertTrue(actions.saveDraft(for: "D0028"))
        try photoLeaves(item)
        for remark in ["two", ""] {
            var kept: [String] = []
            if !actions.isWriting(photoID: "D0028") { actions.updateDraft("one", for: "D0028") }
            actions.takeBackAfterDailySend(of: remark, photoIDs: ["D0028"]) { (words: String, photoID: String) in
                kept.append("\(photoID): \(words)")
            }
            XCTAssertEqual(kept, ["D0028: one"], "sent: \(remark)")
            XCTAssertFalse(try everyWord().contains("one"))
        }

        // Words that did go out are not kept a second time.
        actions.updateDraft("one", for: "D0028")
        actions.takeBackAfterDailySend(of: "one\n", photoIDs: ["D0028"]) { _, _ in XCTFail("was sent") }

        // Their letters inside other words are not the words.
        var kept: [String] = []
        actions.updateDraft("Love", for: "D0028")
        actions.takeBackAfterDailySend(of: "Lovely evening", photoIDs: ["D0028"]) { words, _ in kept.append(words) }
        XCTAssertEqual(kept, ["Love"])
    }

    /// The first try from the sheet failed after the photo left.
    func testARetrySendsTheSameWordsAsTheFirstTry() {
        var box = BoxSittings()
        box.typed(on: "D0028")
        box.sheetOpened(on: "D0028")
        box.sendFailed(on: box.sending(shown: nil, fromSheet: true, isOpen: { _ in true }))
        XCTAssertEqual(box.sending(shown: nil, fromSheet: false, isOpen: { _ in true }), "D0028", "send button")
        box.sheetOpened(on: nil)
        XCTAssertEqual(box.sending(shown: nil, fromSheet: true, isOpen: { _ in true }), "D0028", "another circle")
        box.startAnew()
        XCTAssertNil(box.sending(shown: nil, fromSheet: false, isOpen: { _ in true }), "typed on")
    }

    /// The owner takes their photo out of the share: this person's words stay
    /// without it (`SyncModelApplier.delete`).
    private func photoLeaves(_ item: MediaItem) throws {
        for memory in Array(item.memories) where AuthorNames.isLocal(memory.authorAccountID) {
            memory.mediaID = item.id
            memory.mediaItem = nil
        }
        context.delete(item)
        try context.save()
    }

    private func words(on photoID: String) throws -> [Memory] {
        try context.fetch(FetchDescriptor<Memory>()).filter { $0.mediaID == photoID && AuthorNames.isLocal($0.authorAccountID) }
    }

    /// The remark goes to Daily after the photo left the share: it must not be
    /// back on the photo when that returns. Earlier words stay.
    func testADailyOnlyRemarkLeavesAlsoWithoutItsPhoto() throws {
        for photoID in ["D0031", "D0028"] {
            for (inBackground, underRecent) in [(false, false), (true, false), (false, true), (true, true)] {
                try openSession()
                let item: MediaItem = try XCTUnwrap(
                    context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first
                )
                item.photosLocalIdentifier = localID
                try context.save()
                let before: String? = item.ownMemory?.text
                let versions: [String] = item.ownMemory?.revisions.map(\.text) ?? []
                func pause(_ text: String) {
                    if underRecent {
                        save(text, .pause, openedWith: before ?? "")
                    } else {
                        session.actions.updateDraft(text, for: photoID)
                        XCTAssertTrue(session.actions.saveDraft(for: photoID))
                    }
                }
                pause("Only for a circle")
                if inBackground {
                    session.actions.flushAllDrafts()
                    pause("Only for a circle, still")
                }
                let own: String = try XCTUnwrap(item.ownMemory).id
                try photoLeaves(item)
                XCTAssertEqual(try words(on: photoID).count, 1)

                if underRecent {
                    save(before ?? "", .takenBack, openedWith: before ?? "")
                } else {
                    session.actions.discardWritingForDailyQuickSend(for: photoID)
                }
                let left: [Memory] = try words(on: photoID)
                let name = "\(photoID) background: \(inBackground) Recent: \(underRecent)"
                XCTAssertEqual(left.map(\.text), before.map { [$0] } ?? [], name)
                XCTAssertEqual(left.first?.revisions.map(\.text).sorted() ?? [], versions.sorted(), name)
                XCTAssertFalse(try everyWord().contains { $0.contains("Only for a circle") }, name)
                XCTAssertFalse(UnfinishedWords.shared.holds(SyncRecordKey(.memory, own)), name)
                if before == nil { XCTAssertTrue(deleted.contains(SyncRecordKey(.memory, own)), name) }
            }
        }
    }

    /// Words that are kept, not sent to Daily, stay when the photo leaves.
    func testWordsKeptOnAPhotoThatLeavesStay() throws {
        let photoID = "D0028"
        let item: MediaItem = try XCTUnwrap(
            context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first
        )
        session.actions.updateDraft("What a day", for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
        try photoLeaves(item)
        session.actions.leaveWriting(for: photoID)
        XCTAssertEqual(try words(on: photoID).map(\.text), ["What a day"])
    }
}
