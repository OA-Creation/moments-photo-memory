import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// The bar says "Sent to" while the five seconds run. When the send then does
/// not go out, the person must be told and able to send it again. Synthetic
/// photos, in-memory stores and temporary folders only.
@MainActor
final class PhoneFailedDailySendTests: XCTestCase {
    private var folder: URL!
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        // Off in the unit-test host; without it the shelf never lists a photo.
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneFailedDailySend-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        try? FileManager.default.removeItem(at: folder)
    }

    private var pendingURL: URL { DailySendQueue.pendingStoreURL(accountFolder: folder) }

    private func makeQuickSend(
        _ dispatcher: FailedSendDispatcher, window: TimeInterval = 0, background: (any DailySendBackgroundTaskGuard)? = nil
    ) throws -> PhoneDailyQuickSend {
        PhoneDailyQuickSend(
            container: try MomentsPersistence.makeContainer(inMemory: true),
            dailyCirclesEnabled: { true },
            sendQueue: DailySendQueue(
                dispatcher: dispatcher, windowSeconds: window, backgroundGuard: background,
                pendingStoreURL: pendingURL, isDailyCirclesEnabled: { true }
            )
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

    private func send(_ words: String, id: String, photoID: String = "photo", with quickSend: PhoneDailyQuickSend) async throws {
        let draft = DailySendDraft(id: id, recipients: [.couple], remarkText: words, photosLocalIdentifier: photoID)
        let result = quickSend.enqueueSend(draft: draft, imageSource: .encodedData(try jpeg()), recipientNames: ["Us"])
        guard case .success = result else { return XCTFail("Expected the send to be queued") }
    }

    func testAFailedSendWithoutWordsIsStillToldAfterARelaunchAndGoesOutAgainOnce() async throws {
        let before = try makeQuickSend(FailedSendDispatcher(fails: true))
        try await send("", id: "failed", with: before)
        await before.waitForInFlightSends()
        XCTAssertEqual(before.failedSends.map(\.id), ["failed"])

        let dispatcher = FailedSendDispatcher()
        let after = try makeQuickSend(dispatcher)
        XCTAssertEqual(after.failedSends.map(\.id), ["failed"], "Quitting must not hide a send that never went out")
        let again = after.sendAgain(
            draftID: "failed", imageSource: .encodedData(try jpeg()), hasPartnerShare: true, myInitial: "M", partnerInitial: "L"
        )
        XCTAssertEqual(try again.get().id, "failed", "The same ID, so it cannot arrive twice")
        XCTAssertTrue(after.failedSends.isEmpty)
        await after.waitForInFlightSends()
        XCTAssertEqual(dispatcher.sentIDs, ["failed"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL.path))
        XCTAssertTrue(try makeQuickSend(dispatcher).failedSends.isEmpty)
    }

    func testSendingAgainNamesTheRecipientsAndCanBeUndone() async throws {
        let before = try makeQuickSend(FailedSendDispatcher(fails: true))
        try await send("Coffee", id: "failed", with: before)
        await before.waitForInFlightSends()

        let after = try makeQuickSend(FailedSendDispatcher(), window: 5)
        _ = try after.sendAgain(
            draftID: "failed", imageSource: .encodedData(try jpeg()), hasPartnerShare: true, myInitial: "M", partnerInitial: "L"
        ).get()
        XCTAssertEqual(after.activeUndoBanner?.recipientNames.count, 1)
        XCTAssertEqual(after.activeUndoBanner?.avatarInitials, ["M", "L"])
        XCTAssertEqual(after.activeUndoBanner?.isCoupleOnly, true)
        XCTAssertEqual(after.undoActiveSend()?.remarkText, "Coffee")
        XCTAssertTrue(after.failedSends.isEmpty, "Taken back by the person: nothing failed")
        XCTAssertEqual(after.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["Coffee"])
    }

    func testASecondFailureIsToldAgain() async throws {
        let quickSend = try makeQuickSend(FailedSendDispatcher(fails: true))
        try await send("Coffee", id: "failed", with: quickSend)
        await quickSend.waitForInFlightSends()
        _ = try quickSend.sendAgain(draftID: "failed", imageSource: .encodedData(try jpeg()), hasPartnerShare: true).get()
        await quickSend.waitForInFlightSends()
        XCTAssertEqual(quickSend.failedSends.map(\.id), ["failed"])
    }

    /// Sent from the photo's own page instead of the notice: a tap on "Try
    /// again" afterwards would deliver the photo twice.
    func testSendingThePhotoFromItsPageSettlesAnEarlierFailureWithoutWords() async throws {
        let before = try makeQuickSend(FailedSendDispatcher(fails: true))
        for (id, photoID) in [("same", "photo"), ("other", "another")] {
            try await send("", id: id, photoID: photoID, with: before)
            await before.waitForInFlightSends()
        }
        let after = try makeQuickSend(FailedSendDispatcher())
        try await send("With words now", id: "new", with: after)
        await after.waitForInFlightSends()
        XCTAssertEqual(after.failedSends.map(\.id), ["other"])
    }

    func testAFailureIsSettledOnlyForThePeopleWhoGotThePhotoMeanwhile() async throws {
        let circle = DailyRecipient.circle(id: "friends")
        func fail(to recipients: [DailyRecipient]) async throws -> DailySendQueue {
            let queue = DailySendQueue(
                dispatcher: FailedSendDispatcher(fails: true), windowSeconds: 0,
                pendingStoreURL: pendingURL, isDailyCirclesEnabled: { true }
            )
            let draft = DailySendDraft(id: "failed", recipients: recipients, remarkText: "", photosLocalIdentifier: "photo")
            _ = try queue.enqueue(draft, imageSource: .encodedData(try jpeg())).get()
            await queue.waitForInFlightCommits()
            return queue
        }

        // Everyone of the failed send gets it now, and one more.
        let fewer = try await fail(to: [.couple])
        fewer.settleFailure(draftID: "failed", sentTo: [.couple, circle])
        XCTAssertTrue(fewer.failedItems.isEmpty)

        // The circle still misses it, also after a relaunch.
        let more = try await fail(to: [.couple, circle])
        more.settleFailure(draftID: "failed", sentTo: [.couple])
        XCTAssertEqual(more.failedItems.map(\.draft.recipients), [[circle]])
        XCTAssertEqual(try makeQuickSend(FailedSendDispatcher()).failedSends.map(\.draft.recipients), [[circle]])
    }

    func testQuittingInsideTheFiveSecondsIsTold() async throws {
        let before = try makeQuickSend(FailedSendDispatcher(), window: 5)
        try await send("", id: "countdown", with: before)
        XCTAssertTrue(before.failedSends.isEmpty)
        XCTAssertEqual(try makeQuickSend(FailedSendDispatcher()).failedSends.map(\.id), ["countdown"])
    }

    func testASendStoppedInTheBackgroundIsTold() async throws {
        let background = ExpiringBackgroundGuard()
        let quickSend = try makeQuickSend(FailedSendDispatcher(), window: 5, background: background)
        try await send("", id: "background", with: quickSend)
        background.expire?()
        XCTAssertEqual(quickSend.failedSends.map(\.id), ["background"])
    }

    func testClosingTheNoticeKeepsTheWordsAndForgetsASendWithoutWords() async throws {
        let quickSend = try makeQuickSend(FailedSendDispatcher(fails: true))
        try await send("Coffee", id: "words", with: quickSend)
        await quickSend.waitForInFlightSends()
        try await send("", id: "picture", with: quickSend)
        await quickSend.waitForInFlightSends()
        XCTAssertEqual(quickSend.failedSends.map(\.id), ["words", "picture"])

        quickSend.dismissFailedSend(draftID: "picture")
        quickSend.dismissFailedSend(draftID: "words")
        for current in [quickSend, try makeQuickSend(FailedSendDispatcher())] {
            XCTAssertTrue(current.failedSends.isEmpty, "Closed stays closed, also after a relaunch")
            XCTAssertEqual(current.unsentWords(forPhotoIDs: ["photo"]).map(\.text), ["Coffee"])
            XCTAssertEqual(current.unsentDrafts.map(\.id), ["words"])
        }
    }

    /// Words the person took back or left out of a send did not fail.
    func testWordsThePersonKeptBackAreNotTold() async throws {
        let quickSend = try makeQuickSend(FailedSendDispatcher(), window: 5)
        try await send("Undone", id: "undone", with: quickSend)
        XCTAssertNotNil(quickSend.undoActiveSend())
        quickSend.keepWordsLeftOut("Left out", photoID: "photo", otherPhotoIDs: [])
        XCTAssertTrue(quickSend.failedSends.isEmpty)
        XCTAssertTrue(try makeQuickSend(FailedSendDispatcher()).failedSends.isEmpty)
    }

    func testNothingIsSentAgainWhenTheRecipientIsGone() async throws {
        let dispatcher = FailedSendDispatcher(fails: true)
        let quickSend = try makeQuickSend(dispatcher)
        try await send("Coffee", id: "failed", with: quickSend)
        await quickSend.waitForInFlightSends()
        let draft = try XCTUnwrap(quickSend.failedSends.first?.draft)
        XCTAssertTrue(quickSend.canSendAgain(draft, hasPartnerShare: true))
        XCTAssertFalse(quickSend.canSendAgain(draft, hasPartnerShare: false))
        let refused = quickSend.sendAgain(draftID: "failed", imageSource: .encodedData(try jpeg()), hasPartnerShare: false)
        XCTAssertEqual(refused, .failure(.invalidRecipients))
        XCTAssertEqual(quickSend.failedSends.map(\.id), ["failed"])
    }

    func testAnotherAccountSeesNoFailedSend() async throws {
        let quickSend = try makeQuickSend(FailedSendDispatcher(fails: true))
        try await send("", id: "failed", with: quickSend)
        await quickSend.waitForInFlightSends()
        quickSend.clearForAccountSwitch()
        XCTAssertTrue(quickSend.failedSends.isEmpty)
    }

    func testThePictureIsFoundAgainByTheIDsOfTheDraft() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let items = try session.container.mainContext.fetch(FetchDescriptor<MediaItem>())
        let item = try XCTUnwrap(items.first { (item: MediaItem) in session.shelf.photo(id: item.id) != nil })
        let recent = RecentPhotosController(provider: SyntheticRecentPhotosProvider(authorizationStatus: .authorized))
        let picture: (DailySendDraft) async -> SharedPreview.Rendered? = { (draft: DailySendDraft) in
            await DailySendImageSource.photo(
                of: draft, container: session.container, thumbnails: session.thumbnails, shelf: session.shelf, recentPhotos: { recent }
            ).renderScrubbedPreview()
        }
        let library = DailySendDraft(recipients: [.couple], remarkText: "", photosLocalIdentifier: "gone", otherPhotoIDs: [item.id])
        let fromLibrary = await picture(library)
        XCTAssertNotNil(fromLibrary)
        let fromRecent = await picture(DailySendDraft(recipients: [.couple], remarkText: "", photosLocalIdentifier: "synth-today-1"))
        XCTAssertNotNil(fromRecent)

        // Sent from Recent, then deleted in Moments: Apple Photos still has it.
        item.deletedAt = .now
        try session.container.mainContext.save()
        let deleted = DailySendDraft(
            recipients: [.couple], remarkText: "", photosLocalIdentifier: "synth-today-1", otherPhotoIDs: [item.id]
        )
        let fromDeleted = await picture(deleted)
        XCTAssertNil(fromDeleted, "A photo in Recently Deleted must not go out")

        // Brought into the library only after it was sent.
        item.photosLocalIdentifier = "synth-today-1"
        try session.container.mainContext.save()
        let fromImported = await picture(DailySendDraft(recipients: [.couple], remarkText: "", photosLocalIdentifier: "synth-today-1"))
        XCTAssertNil(fromImported)
    }

    func testTheNoticeShowsTheStartOfTheWords() {
        XCTAssertNil(FailedSendNotice.shownWords(" \n "))
        XCTAssertEqual(FailedSendNotice.shownWords("Coffee\nby the window"), "Coffee by the window")
        let long: String? = FailedSendNotice.shownWords(String(repeating: "a", count: 200))
        XCTAssertEqual(long?.count, FailedSendNotice.longestWords)
        XCTAssertEqual(long?.last, "…")
    }
}

@MainActor
private final class FailedSendDispatcher: DailySendDispatcher {
    private let fails: Bool
    private(set) var sentIDs: [String] = []

    init(fails: Bool = false) { self.fails = fails }

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        if fails { throw DailySendError.targetSlotUnavailable }
        sentIDs.append(draft.id)
        return Dictionary(uniqueKeysWithValues: targets.map { (target: DailyRecipient) in (target, draft.id) })
    }
}

@MainActor
private final class ExpiringBackgroundGuard: DailySendBackgroundTaskGuard {
    private(set) var expire: (@MainActor () -> Void)?

    func begin(onExpire: @escaping @MainActor () -> Void) { expire = onExpire }
    func end() {}
}
