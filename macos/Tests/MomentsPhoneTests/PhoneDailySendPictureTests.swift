import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// iOS empties the memory cache while the app is in the background, so a daily
/// send may start without a picture in memory. Synthetic photos and in-memory
/// stores only.
@MainActor
final class PhoneDailySendPictureTests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        // Off in the unit-test host; without it the shelf never lists a photo.
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws { PhotoReplica.isEnabled = wasReplicaEnabled }

    private func openSession() async throws -> (session: PhoneSession, item: MediaItem) {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let items = try session.container.mainContext.fetch(FetchDescriptor<MediaItem>())
        let item = try XCTUnwrap(items.first { (item: MediaItem) in session.shelf.photo(id: item.id) != nil })
        return (session, item)
    }

    private func makeQueue(_ dispatcher: PictureDispatcher) -> DailySendQueue {
        DailySendQueue(dispatcher: dispatcher, windowSeconds: 0, isDailyCirclesEnabled: { true })
    }

    private func send(_ source: DailySendImageSource, photoID: String, with queue: DailySendQueue) async throws -> DailySendItem {
        let draft = DailySendDraft(
            id: "send", recipients: [.couple], remarkText: "Coffee by the window", photosLocalIdentifier: photoID
        )
        _ = try queue.enqueue(draft, imageSource: source).get()
        queue.tick()
        await queue.waitForInFlightCommits()
        return try XCTUnwrap(queue.items.first)
    }

    func testLibraryPhotoWithAnEmptyCacheIsLoadedAndSent() async throws {
        let (session, item) = try await openSession()
        XCTAssertNil(session.thumbnails.bestCachedImage(for: item.id), "The cache must be empty for this test")
        let dispatcher = PictureDispatcher()
        let sent = try await send(
            .photo(id: item.id, longEdgePixels: 640, deck: nil, thumbnails: session.thumbnails, shelf: session.shelf),
            photoID: item.id, with: makeQueue(dispatcher)
        )
        XCTAssertEqual(sent.status, .sent(momentIDsByRecipient: [.couple: "send"]))
        XCTAssertEqual(dispatcher.sentWords, ["Coffee by the window"])
    }

    /// The page and its deck are gone by the time the five seconds are over.
    func testRecentPhotoWithAnEmptyCacheIsLoadedAndSentAfterItsPageClosed() async throws {
        let (session, _) = try await openSession()
        let controller = RecentPhotosController(provider: SyntheticRecentPhotosProvider(authorizationStatus: .authorized))
        await controller.prepareIfNeeded()
        var deck: PhoneRecentPhotoDeck? = PhoneRecentPhotoDeck(
            photos: [RecentLocalPhoto(id: "local", localAssetID: "synth-today-1", date: Date(timeIntervalSince1970: 1_764_750_000))],
            photosController: controller,
            dayMemoryStore: RecentDayMemoryStore(persistsIn: nil)
        )
        XCTAssertNil(controller.anyCachedThumbnail(forLocalIdentifier: "synth-today-1"), "The cache must be empty for this test")
        let source = DailySendImageSource.photo(
            id: "local", longEdgePixels: 480, deck: deck, thumbnails: session.thumbnails, shelf: session.shelf
        )
        deck = nil
        let dispatcher = PictureDispatcher()
        let sent = try await send(source, photoID: "local", with: makeQueue(dispatcher))
        XCTAssertEqual(sent.status, .sent(momentIDsByRecipient: [.couple: "send"]))
        XCTAssertEqual(dispatcher.sentWords, ["Coffee by the window"])
    }

    func testPhotoThatCannotBeLoadedFailsKeepsItsWordsAndLogsWhy() async throws {
        let (session, item) = try await openSession()
        item.deletedAt = .now
        try session.container.mainContext.save()
        let dispatcher = PictureDispatcher()
        let queue = makeQueue(dispatcher)
        MomentsLog.journal.removeAll()
        let failed = try await send(
            .photo(id: item.id, longEdgePixels: 640, deck: nil, thumbnails: session.thumbnails, shelf: session.shelf),
            photoID: item.id, with: queue
        )
        XCTAssertEqual(failed.status, .failed(reason: "previewRenderFailed"))
        XCTAssertEqual(dispatcher.sentWords, [])
        XCTAssertEqual(queue.undeliveredItems.map(\.draft.remarkText), ["Coffee by the window"])
        let names: [String] = MomentsLog.journal.recent.map(\.name)
        XCTAssertTrue(names.contains("daily-send-failed:no-picture"), "\(names)")
    }
}

@MainActor
private final class PictureDispatcher: DailySendDispatcher {
    private(set) var sentWords: [String] = []

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        sentWords.append(draft.remarkText)
        return Dictionary(uniqueKeysWithValues: targets.map { (target: DailyRecipient) in (target, draft.id) })
    }
}
