import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// The writing page lets go of the words the moment the paper plane is
/// tapped, so a daily send that never goes out must keep them and give them
/// back. Synthetic in-memory stores and temporary folders only.
@MainActor
final class PhoneUnsentDailyWordsTests: XCTestCase {
    private var folder: URL!
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        // Off in the unit-test host; without it the shelf never lists a photo.
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneUnsentDailyWords-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        try? FileManager.default.removeItem(at: folder)
    }

    private var pendingURL: URL { DailySendQueue.pendingStoreURL(accountFolder: folder) }

    private func quickSend(failing: Bool = false, window: TimeInterval = 0) throws -> PhoneDailyQuickSend {
        let queue = DailySendQueue(
            dispatcher: UnsentWordsDispatcher(fails: failing),
            windowSeconds: window,
            pendingStoreURL: pendingURL,
            isDailyCirclesEnabled: { true }
        )
        return PhoneDailyQuickSend(
            container: try MomentsPersistence.makeContainer(inMemory: true),
            dailyCirclesEnabled: { true },
            sendQueue: queue
        )
    }

    private func jpeg() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60))
        let image = renderer.image { (context: UIGraphicsImageRendererContext) in
            UIColor.brown.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
    }

    private func send(
        _ text: String, id: String, photoID: String, otherPhotoIDs: [String]? = nil, with quickSend: PhoneDailyQuickSend
    ) async throws {
        let draft = DailySendDraft(
            id: id, recipients: [.couple], remarkText: text, photosLocalIdentifier: photoID, otherPhotoIDs: otherPhotoIDs
        )
        let result = quickSend.enqueueSend(draft: draft, imageSource: .encodedData(try jpeg()), recipientNames: ["Us"])
        guard case .success = result else { return XCTFail("Expected the send to be queued") }
    }

    private func openSession() async throws -> (session: PhoneSession, item: MediaItem) {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.shelf.isBuilt, "The demo chapters did not load")
        let items = try session.container.mainContext.fetch(FetchDescriptor<MediaItem>())
        let item = try XCTUnwrap(items.first { (item: MediaItem) in
            item.ownMemory == nil && session.shelf.photo(id: item.id) != nil
        })
        return (session, item)
    }

    func testFailedSendKeepsItsWordsAcrossRelaunch() async throws {
        let before = try quickSend(failing: true)
        try await send("Coffee by the window", id: "failed", photoID: "photo", with: before)
        await before.waitForInFlightSends()
        XCTAssertEqual(before.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["Coffee by the window"])

        let after = try quickSend()
        XCTAssertEqual(after.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["Coffee by the window"])
        XCTAssertTrue(after.unsentWords(forPhotoIDs: ["another"]).isEmpty)
    }

    func testQuittingInsideTheCountdownKeepsTheWords() async throws {
        let before = try quickSend(window: 5)
        try await send("Sunset", id: "countdown", photoID: "photo", with: before)

        let after = try quickSend()
        XCTAssertEqual(after.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["Sunset"])
    }

    /// A photo sent from Recent goes by the system photo's ID; in chapters
    /// and Moments the same photo has the library's.
    func testWordsSentFromRecentComeBackFromTheOtherPagesToo() async throws {
        let before = try quickSend(failing: true)
        try await send("Coffee", id: "failed", photoID: "system", otherPhotoIDs: ["cloud", "library"], with: before)
        await before.waitForInFlightSends()

        let after = try quickSend()
        for photoID in ["system", "library", "cloud"] {
            XCTAssertEqual(after.unsentWords(forPhotoIDs: [photoID]).map(\.text), ["Coffee"], photoID)
        }
        XCTAssertEqual(after.unsentWords(forPhotoIDs: ["library"]).first?.recipients, [.couple])
    }

    func testWordsLeftOutOfASendWaitForAChoiceOnEveryPageOfThePhoto() throws {
        try quickSend().keepWordsLeftOut("one", photoID: "library", otherPhotoIDs: ["recent", "library"])
        let after = try quickSend()
        for photoID in ["recent", "library"] {
            let words = after.unsentWords(forPhotoIDs: [photoID])
            XCTAssertEqual(words.map(\.text), ["one"])
            XCTAssertEqual(words.map(\.recipients), [[]], "never the partner by default")
        }
    }

    func testTwoFailedSendsOfOnePhotoBothStayAndASentOneDoesNot() async throws {
        let failing = try quickSend(failing: true)
        try await send("First", id: "one", photoID: "photo", with: failing)
        await failing.waitForInFlightSends()
        try await send("Second", id: "two", photoID: "photo", with: failing)
        await failing.waitForInFlightSends()
        XCTAssertEqual(failing.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["First", "Second"])

        // Given back, sent again: the old drafts go and nothing comes back.
        let working = try quickSend()
        try await send("First\nSecond", id: "again", photoID: "photo", with: working)
        working.discardUnsentWords(draftIDs: ["one", "two"])
        await working.waitForInFlightSends()
        XCTAssertTrue(working.unsentWords(forPhotoIDs: ["photo"]).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL.path))
        XCTAssertTrue(try quickSend().unsentWords(forPhotoIDs: ["photo"]).isEmpty)
    }

    func testAnotherAccountNeverGetsTheWords() async throws {
        let first = try quickSend(failing: true)
        try await send("Private words", id: "failed", photoID: "photo", with: first)
        await first.waitForInFlightSends()
        first.clearForAccountSwitch()
        XCTAssertTrue(first.unsentWords(forPhotoIDs: ["photo"]).isEmpty)
        // The first account's file waits for that account.
        XCTAssertEqual(try quickSend().unsentWords(forPhotoIDs: ["photo"]).count, 1)
    }

    func testWordsGivenBackAreSavedOnlyWhenThePersonTouchesOrKeepsThem() async throws {
        let (session, item) = try await openSession()
        let actions = session.actions
        var settled: [Set<String>] = []
        actions.onUnsentWordsSettled = { (ids: Set<String>) in settled.append(ids) }

        // Looked at and left alone: nothing reaches the chapter.
        actions.beginWriting(for: item.id)
        actions.giveBackUnsentWords([(id: "unsent", text: "For the friends")], for: item.id)
        XCTAssertEqual(actions.memoryText(for: item.id), "For the friends")
        actions.flushAllDrafts()
        XCTAssertTrue(actions.commitForBackground(for: item.id))
        XCTAssertEqual(actions.memoryText(for: item.id), "For the friends", "Coming back to the open page still shows the words")
        XCTAssertTrue(actions.leaveWriting(for: item.id))
        XCTAssertNil(item.ownMemory)
        XCTAssertEqual(actions.memoryText(for: item.id), "")
        XCTAssertTrue(settled.isEmpty, "Untouched words come back the next time")

        // Kept with the checkmark: saved as they are, and the draft goes.
        actions.beginWriting(for: item.id)
        actions.giveBackUnsentWords([(id: "unsent", text: "For the friends")], for: item.id)
        actions.keepUnsentWords(for: item.id)
        XCTAssertTrue(actions.leaveWriting(for: item.id))
        XCTAssertEqual(item.ownMemory?.text, "For the friends")
        XCTAssertEqual(settled, [["unsent"]])

        // Saved words stay in front of what comes back later.
        actions.beginWriting(for: item.id)
        actions.giveBackUnsentWords([(id: "later", text: "Second try")], for: item.id)
        XCTAssertEqual(actions.memoryText(for: item.id), "For the friends\nSecond try")
        actions.updateDraft("For the friends, second try", for: item.id)
        XCTAssertTrue(actions.leaveWriting(for: item.id))
        XCTAssertEqual(item.ownMemory?.text, "For the friends, second try")
        XCTAssertEqual(settled, [["unsent"], ["later"]])
    }

    func testUndoneWordsKeepTheirRecipientsAndSaveNothingUntouched() async throws {
        let (session, item) = try await openSession()
        let sending = try quickSend(window: 5)
        let circle = try await sending.createCircle(name: "Friends")
        let draft = DailySendDraft(
            id: "undone", recipients: [.circle(id: circle.id)], remarkText: "For the friends", photosLocalIdentifier: item.id
        )
        guard case .success = sending.enqueueSend(draft: draft, imageSource: .encodedData(try jpeg()), recipientNames: ["Friends"]) else {
            return XCTFail("Expected the send to be queued")
        }
        let restored = try XCTUnwrap(sending.undoActiveSend())
        let router = PhoneRouter()
        router.tab = .chapters
        XCTAssertTrue(PhoneDailyUndoRestorer.restore(restored: restored, shelf: session.shelf, router: router))
        XCTAssertEqual(router.chaptersPath.last, .photo(item.id, memoryID: nil, opensForWriting: true))

        // Quitting right after undoing keeps them too.
        for quickSend in [sending, try quickSend()] {
            let words = quickSend.unsentWords(forPhotoIDs: [item.id])
            XCTAssertEqual(words.map(\.text), ["For the friends"])
            XCTAssertEqual(words.first?.recipients, [.circle(id: circle.id)])
        }

        // What the page does with them; leaving without a touch saves nothing.
        let words = sending.unsentWords(forPhotoIDs: [item.id])
        session.actions.beginWriting(for: item.id)
        session.actions.giveBackUnsentWords(words.map { (id: $0.id, text: $0.text) }, for: item.id)
        XCTAssertEqual(session.actions.memoryText(for: item.id), "For the friends")
        XCTAssertTrue(session.actions.leaveWriting(for: item.id))
        XCTAssertNil(item.ownMemory)
        XCTAssertEqual(sending.unsentWords(forPhotoIDs: [item.id]).count, 1)
    }

    /// Words the photo holds already are not shown twice, but sending or
    /// keeping them still settles the draft, or it would come back later.
    func testWordsTheBoxHoldsAlreadyAreSettledToo() async throws {
        let (session, item) = try await openSession()
        let actions = session.actions
        var settled: [Set<String>] = []
        actions.onUnsentWordsSettled = { (ids: Set<String>) in settled.append(ids) }
        actions.beginWriting(for: item.id)
        actions.updateDraft("Morning coffee", for: item.id)
        XCTAssertTrue(actions.leaveWriting(for: item.id))

        actions.beginWriting(for: item.id)
        actions.giveBackUnsentWords([(id: "undone", text: "Morning coffee")], for: item.id)
        XCTAssertEqual(actions.memoryText(for: item.id), "Morning coffee")
        XCTAssertEqual(actions.unsentDraftIDs(for: item.id), ["undone"])
        actions.keepUnsentWords(for: item.id)
        XCTAssertTrue(actions.leaveWriting(for: item.id))
        XCTAssertEqual(item.ownMemory?.text, "Morning coffee")
        XCTAssertEqual(settled, [["undone"]])
    }

    func testWordsOfADeletedPhotoAreNotSavedAnywhereAndNotForgotten() async throws {
        let (session, item) = try await openSession()
        let actions = session.actions
        var settled: [Set<String>] = []
        actions.onUnsentWordsSettled = { (ids: Set<String>) in settled.append(ids) }
        item.deletedAt = .now
        try session.container.mainContext.save()

        actions.beginWriting(for: item.id)
        actions.giveBackUnsentWords([(id: "unsent", text: "Still here")], for: item.id)
        _ = actions.leaveWriting(for: item.id)
        XCTAssertNil(item.ownMemory)
        XCTAssertTrue(settled.isEmpty)
    }
}

private struct UnsentWordsDispatcher: DailySendDispatcher {
    let fails: Bool

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        if fails { throw DailySendError.targetSlotUnavailable }
        return Dictionary(uniqueKeysWithValues: targets.map { (target: DailyRecipient) in (target, draft.id) })
    }
}
