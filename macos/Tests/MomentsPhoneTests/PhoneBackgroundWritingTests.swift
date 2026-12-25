import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// The app goes to the background while a box is open. The words are saved,
/// but until the person leaves the box a daily-only send takes them back, and
/// the AI reads none of them.
@MainActor
final class PhoneBackgroundWritingTests: XCTestCase {
    private var session: PhoneSession!
    private var deleted = Set<SyncRecordKey>()
    private var organizer = ReadWords()
    private var defaults: UserDefaults!
    private let suite = "PhoneBackgroundWriting-\(UUID().uuidString)"
    /// A photo with a memory, and one without.
    private let written = "D0031"
    private let blank = "D0028"

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try openSession()
    }

    override func tearDown() async throws {
        session = nil
        defaults.removePersistentDomain(forName: suite)
    }

    private func openSession() throws {
        deleted = []
        organizer = ReadWords()
        defaults.removePersistentDomain(forName: suite)
        session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { [weak self] (_: Set<SyncRecordKey>, gone: Set<SyncRecordKey>) in self?.deleted.formUnion(gone) }
        )
    }

    private var context: ModelContext { session.container.mainContext }
    private var actions: PhoneActions { session.actions }

    /// The app started again on the same library, with an AI that notes what it reads.
    private func launch() -> PhoneActions {
        let organizer: ReadWords = self.organizer
        return PhoneActions(
            store: session.store, context: context, notes: PhotoNoteService(makeOrganizers: { [organizer] }),
            autosaveDelay: .seconds(60), commentDraftsDefaults: defaults
        )
    }

    private func item(_ photoID: String) throws -> MediaItem {
        try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })).first)
    }

    /// Every word the partner or another device could read.
    private func everyWord() throws -> [String] {
        try context.fetch(FetchDescriptor<Memory>()).map(\.text).sorted()
            + context.fetch(FetchDescriptor<MemoryRevision>()).map(\.text).sorted()
    }

    private func arriveFromTheMac(_ text: String, on photoID: String) throws {
        let own: Memory = try XCTUnwrap(item(photoID).ownMemory)
        own.text = text
        own.updatedAt = .now
        own.revision += 1
        try context.save()
    }

    private func marks() -> [String: String] {
        defaults.dictionary(forKey: PhoneActions.unreadByAIDefaultsKey) as? [String: String] ?? [:]
    }

    private func expectRead(_ words: [String], _ what: String = "", line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while organizer.words != words, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        // Nothing more comes.
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(organizer.words, words, what, line: line)
    }

    // MARK: A daily-only send after coming back

    /// With and without a pause before, more than once, typing on or not.
    func testADailyOnlySendTakesEverythingBack() throws {
        let before: [String] = try everyWord()
        for photoID in [blank, written] {
            for pauses in [true, false] {
                for typesOn in [false, true] {
                    var remark = "Only for a circle"
                    for _ in 0 ..< 2 {
                        remark += "!"
                        actions.updateDraft(remark, for: photoID)
                        if pauses { XCTAssertTrue(actions.saveDraft(for: photoID)) }
                        XCTAssertTrue(actions.commitForBackground(for: photoID))
                        actions.flushAllDrafts()
                        XCTAssertTrue(actions.isSetAside(photoID: photoID))
                        XCTAssertTrue(try everyWord().contains(remark), "saved: nobody may come back")
                    }
                    if typesOn { remark += " Now"; actions.updateDraft(remark, for: photoID) }
                    actions.takeBackAfterDailySend(of: remark, photoIDs: [photoID]) { _, _ in XCTFail("was sent") }
                    XCTAssertEqual(try everyWord(), before, "\(photoID) \(pauses) \(typesOn)")
                    XCTAssertFalse(actions.isSetAside(photoID: photoID))
                }
            }
        }
        XCTAssertFalse(deleted.isEmpty, "the partner's copy goes too")
    }

    /// The Mac changed or deleted the memory meanwhile: its words count, on
    /// return, at the next trip to the background and after the send.
    func testNewerWordsFromTheMacStay() throws {
        for photoID in [blank, written] {
            for typesOn in [false, true] {
                try openSession()
                actions.updateDraft("Only for a circle", for: photoID)
                XCTAssertTrue(actions.commitForBackground(for: photoID))
                try arriveFromTheMac("Finished on the Mac", on: photoID)
                XCTAssertEqual(actions.memoryText(for: photoID), "Finished on the Mac")
                actions.beginWriting(for: photoID)
                XCTAssertTrue(actions.commitForBackground(for: photoID))
                XCTAssertEqual(try item(photoID).ownMemory?.text, "Finished on the Mac")
                if typesOn {
                    actions.updateDraft("Another remark", for: photoID)
                    XCTAssertTrue(actions.commitForBackground(for: photoID))
                }
                let remark: String = actions.memoryText(for: photoID)
                actions.takeBackAfterDailySend(of: remark, photoIDs: [photoID]) { _, _ in XCTFail("nothing was left out") }
                XCTAssertEqual(try item(photoID).ownMemory?.text, "Finished on the Mac")
                XCTAssertFalse(try everyWord().contains { $0.contains("remark") || $0.contains("circle") })
            }
        }
        try openSession()
        actions.updateDraft("Only for a circle", for: written)
        XCTAssertTrue(actions.commitForBackground(for: written))
        context.delete(try XCTUnwrap(item(written).ownMemory))
        try context.save()
        actions.beginWriting(for: written)
        XCTAssertTrue(actions.commitForBackground(for: written))
        XCTAssertTrue(actions.leaveWriting(for: written))
        XCTAssertNil(try item(written).ownMemory, "deleted there")
    }

    /// A Recent draft from the other phone joined the words meanwhile: it
    /// stays, and no part of the remark does, not as an earlier version either.
    func testADraftThatJoinedTheWordsStays() throws {
        for photoID in [blank, written] {
            for (index, opens) in [false, true].enumerated() {
                let before: String? = try item(photoID).ownMemory?.text
                let draft = "From the other phone, \(index)."
                actions.updateDraft("Only for a circle", for: photoID)
                XCTAssertTrue(actions.commitForBackground(for: photoID))
                if opens { actions.beginWriting(for: photoID) }
                actions.saveRecentLocalPhotoDraft(draft, localIdentifier: "other", cloudIdentifier: "cloud-\(photoID)-\(index)")
                try item(photoID).photosCloudIdentifier = "cloud-\(photoID)-\(index)"
                try context.save()
                XCTAssertEqual(actions.reconcilePendingRecentDrafts(), [photoID])
                XCTAssertEqual(try item(photoID).ownMemory?.text, "Only for a circle\n\n" + draft)
                actions.discardWritingForDailyQuickSend(for: photoID)
                XCTAssertEqual(try item(photoID).ownMemory?.text, before.map { $0 + "\n\n" + draft } ?? draft)
                XCTAssertFalse(try everyWord().contains { $0.contains("circle") })
            }
        }
    }

    /// The disk refuses to take the remark out: sync hears of it later.
    func testARemarkTheDiskKeepsIsTakenBackLater() throws {
        defer { SaveProblems.guard.injectFailure = nil }
        actions.updateDraft("Only for a circle", for: blank)
        XCTAssertTrue(actions.commitForBackground(for: blank))
        let key = SyncRecordKey(.memory, try XCTUnwrap(item(blank).ownMemory).id)
        XCTAssertFalse(UnfinishedWords.shared.holds(key), "nobody may come back")
        SaveProblems.guard.injectFailure = { _ in NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError) }
        actions.discardWritingForDailyQuickSend(for: blank)
        XCTAssertTrue(UnfinishedWords.shared.holds(key))
        XCTAssertTrue(deleted.isEmpty)
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(context.saveOrReport())
        XCTAssertEqual(deleted, [key])
        XCTAssertFalse(UnfinishedWords.shared.holds(key))
    }

    /// Finished by hand after coming back: a later daily-only send leaves it.
    func testWordsFinishedAfterComingBackStay() throws {
        for photoID in [blank, written] {
            actions.updateDraft("Kept", for: photoID)
            XCTAssertTrue(actions.commitForBackground(for: photoID))
            actions.beginWriting(for: photoID)
            XCTAssertTrue(actions.leaveWriting(for: photoID))
            actions.updateDraft("Only for a circle", for: photoID)
            XCTAssertTrue(actions.commitForBackground(for: photoID))
            actions.discardWritingForDailyQuickSend(for: photoID)
            XCTAssertEqual(try item(photoID).ownMemory?.text, "Kept")
        }
    }

    /// The page turned to another copy of the photo: words of the same box
    /// that did not go out leave the memory, not the phone.
    func testWordsThatDidNotGoOutAreKept() throws {
        for (step, expected) in [
            ("", ["one"]), ("typed and undone", ["one"]), ("draft joins", ["one"]), ("emptied", []), ("Mac", []),
        ] as [(String, [String])] {
            try openSession()
            actions.updateDraft("one", for: blank)
            XCTAssertTrue(actions.commitForBackground(for: blank))
            switch step {
            case "typed and undone":
                actions.updateDraft("onex", for: blank)
                actions.updateDraft("one", for: blank)
            case "draft joins":
                actions.saveRecentLocalPhotoDraft("a draft", localIdentifier: "other", cloudIdentifier: "cloud-other")
                try item(blank).photosCloudIdentifier = "cloud-other"
                try context.save()
                XCTAssertEqual(actions.reconcilePendingRecentDrafts(), [blank])
            case "emptied": actions.updateDraft("", for: blank)
            case "Mac": try arriveFromTheMac("From the Mac", on: blank)
            default: break
            }
            var kept: [String] = []
            actions.takeBackAfterDailySend(of: "two", photoIDs: [blank]) { words, _ in kept.append(words) }
            XCTAssertEqual(kept, expected, step)
            XCTAssertEqual(try item(blank).ownMemory?.text, ["draft joins": "a draft", "Mac": "From the Mac"][step], step)
        }
    }

    /// The photo left before the background: the box still knows its words.
    func testABoxWhosePhotoLeftStaysOpen() throws {
        let photo: MediaItem = try item(blank)
        actions.updateDraft("Only for a circle", for: blank)
        XCTAssertTrue(actions.saveDraft(for: blank))
        for memory in Array(photo.memories) { memory.mediaID = photo.id; memory.mediaItem = nil }
        context.delete(photo)
        try context.save()
        XCTAssertFalse(actions.commitForBackground(for: blank))
        XCTAssertTrue(actions.isWriting(photoID: blank))
        actions.discardWritingForDailyQuickSend(for: blank)
        XCTAssertFalse(try everyWord().contains("Only for a circle"))
    }

    /// From Recent, a photo in the library and one that is not.
    func testARecentPhotoTakesItBackToo() async throws {
        let before: [String] = try everyWord()
        try item(blank).photosLocalIdentifier = "recent"
        try context.save()
        let phone: PhoneActions = launch()
        func save(_ text: String, _ stage: RecentDraftStage, _ localID: String) {
            phone.saveRecentLocalPhotoDraft(text, localIdentifier: localID, cloudIdentifier: "cloud-\(localID)", stage: stage, openedWith: "")
        }
        for localID in ["recent", "not in the library"] {
            for pauses in [true, false] {
                if pauses { save("Only for a circle", .pause, localID) }
                save("Only for a circle", .background, localID)
                XCTAssertEqual(phone.isSetAside(photoID: blank), localID == "recent")
                save("", .takenBack, localID)
                XCTAssertEqual(try everyWord(), before)
                XCTAssertEqual(phone.recentLocalPhotoDraft(forCloudIdentifier: "cloud-\(localID)"), "")
            }
        }
        try await expectRead([])
        save("On the photo", .background, "recent")
        phone.leaveRecentWriting(localIdentifier: "recent")
        try await expectRead(["On the photo"])
        XCTAssertEqual(try item(blank).ownMemory?.text, "On the photo")
    }

    // MARK: When the AI reads

    /// Once, when the box ends, and only what is new since it was opened.
    func testTheAIReadsTheWordsWhenTheBoxEnds() async throws {
        let earlier: String = try XCTUnwrap(item(written).ownMemory?.text)
        for (photoID, start) in [(blank, ""), (written, earlier + " ")] {
            for end in ["left", "opened and left", "typed on", "sent to Daily"] {
                try openSession()
                let phone: PhoneActions = launch()
                phone.updateDraft(start + "We went", for: photoID)
                XCTAssertTrue(phone.commitForBackground(for: photoID))
                try await expectRead([], end)
                XCTAssertTrue(phone.hasWordsWaitingForAI(for: photoID))
                XCTAssertFalse(phone.retryOrganizing(for: photoID), "a retry sends the whole memory")
                try await expectRead([], end)
                switch end {
                case "opened and left": phone.beginWriting(for: photoID)
                case "typed on": phone.updateDraft(start + "We went home", for: photoID)
                case "sent to Daily": phone.discardWritingForDailyQuickSend(for: photoID)
                default: break
                }
                phone.leaveWriting(for: photoID)
                try await expectRead(end == "sent to Daily" ? [] : [end == "typed on" ? "We went home" : "We went"], "\(photoID) \(end)")
                phone.leaveWriting(for: photoID)
                launch().readWordsOfLastLaunch()
                XCTAssertEqual(organizer.words.count, end == "sent to Daily" ? 0 : 1, "once")
                XCTAssertEqual(marks(), [:])
            }
        }
    }

    /// iOS ended the app: the next launch hands the words over, once, if the
    /// library still says them. What is stored for that holds no words.
    func testTheNextLaunchReadsTheWordsThatAreStillThere() async throws {
        let earlier: String = try XCTUnwrap(item(written).ownMemory?.text)
        for (photoID, start) in [(blank, ""), (written, earlier + " ")] {
            for (fromTheMac, isRead) in [(nil, true), (start + "We went home", true), ("Rewritten", false)] as [(String?, Bool)] {
                try openSession()
                XCTAssertTrue(try item(photoID).ownMemory?.text ?? "" == start.trimmingCharacters(in: .whitespaces))
                let ended: PhoneActions = launch()
                ended.updateDraft(start + "We went", for: photoID)
                XCTAssertTrue(ended.commitForBackground(for: photoID))
                XCTAssertEqual(Array(marks().keys), [photoID])
                XCTAssertFalse("\(marks())".contains("We went"))
                if let fromTheMac { try arriveFromTheMac(fromTheMac, on: photoID) }

                let next: PhoneActions = launch()
                next.readWordsOfLastLaunch()
                XCTAssertEqual(marks(), [:])
                try await expectRead(isRead ? ["We went"] : [], "\(photoID) \(fromTheMac ?? "")")
                next.readWordsOfLastLaunch()
                XCTAssertEqual(organizer.words.count, isRead ? 1 : 0)

                // The words are finished now: a daily-only send leaves them.
                next.updateDraft("Only for a circle", for: photoID)
                next.discardWritingForDailyQuickSend(for: photoID)
                XCTAssertEqual(try item(photoID).ownMemory?.text, fromTheMac ?? start + "We went")
            }
        }
    }

    /// Nothing new to read: an emptied box, one as it was found, and one that
    /// was only opened. The next launch must not send the old memory again.
    func testABoxWithoutNewWordsIsNotListed() async throws {
        let earlier: String = try XCTUnwrap(item(written).ownMemory?.text)
        for goesFirst in [false, true] {
            for last in ["", earlier] {
                try openSession()
                let phone: PhoneActions = launch()
                if goesFirst {
                    phone.updateDraft(earlier + " And more", for: written)
                    XCTAssertTrue(phone.commitForBackground(for: written))
                }
                phone.updateDraft("Second thoughts", for: written)
                XCTAssertTrue(phone.saveDraft(for: written))
                phone.updateDraft(last, for: written)
                XCTAssertTrue(phone.commitForBackground(for: written))
                XCTAssertEqual(marks(), [:], "\(goesFirst) \(last)")
                launch().readWordsOfLastLaunch()
                try await expectRead([])
            }
        }
        // From Recent: erased after coming back, at once or after typing on.
        for typesOn in [false, true] {
            try openSession()
            try item(blank).photosLocalIdentifier = "recent"
            try context.save()
            let phone: PhoneActions = launch()
            for (text, stage) in [("Only for a circle", .background), (typesOn ? "Only" : "", .pause), ("", .pause)] as [(String, RecentDraftStage)] {
                phone.saveRecentLocalPhotoDraft(text, localIdentifier: "recent", cloudIdentifier: nil, stage: stage, openedWith: "")
            }
            XCTAssertEqual(marks(), [:])
        }
        try openSession()
        let phone: PhoneActions = launch()
        phone.beginWriting(for: written)
        XCTAssertTrue(phone.commitForBackground(for: written))
        XCTAssertEqual(marks(), [:])
        XCTAssertFalse(phone.isSetAside(photoID: written))
    }
}

private final class ReadWords: NoteOrganizing, @unchecked Sendable {
    let label = "test-read-words"
    private let lock = NSLock()
    private var read: [String] = []
    var words: [String] { lock.withLock { read } }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        lock.withLock { read.append(context.noteText) }
        return NoteOrganizerResult()
    }
}
