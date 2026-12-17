import Foundation
import MomentsCore
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for `PhoneRecentPhotoDeck`, `PhoneRouter.openRecentLocalPhoto`,
/// and `RecentPhotosController` full-screen image/cache helpers (Product #19).
@MainActor
final class RecentLocalPhotoDeckTests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    func testDeckDeduplicatesOrdersResolvesLibraryPhotosAndPersistsDrafts() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let firstCard: ChapterCard = try XCTUnwrap(session.shelf.cards.first)
        let existingLibraryID: String = try XCTUnwrap(
            firstCard.coverPhotoIDs.first ?? session.shelf.chapter(id: firstCard.id)?.orderedItems.first?.id
        )
        let provider = SyntheticRecentPhotosProvider(authorizationStatus: .authorized)
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()

        let store = RecentDayMemoryStore(persistsIn: nil)
        store.saveLocalPhotoMemory("Morning light on the bridge.", for: "local-1")

        let local1 = RecentLocalPhoto(
            id: "local-1",
            localAssetID: "synth-today-1",
            libraryPhotoID: nil,
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        let local2 = RecentLocalPhoto(
            id: "local-2",
            localAssetID: "synth-today-2",
            libraryPhotoID: nil,
            date: Date(timeIntervalSince1970: 1_764_753_600)
        )
        let linked = RecentLocalPhoto(
            id: "linked-1",
            localAssetID: "synth-yesterday-1",
            libraryPhotoID: existingLibraryID,
            date: Date(timeIntervalSince1970: 1_764_660_000)
        )

        var persisted: [(String, String)] = []
        let deck = PhoneRecentPhotoDeck(
            photos: [local1, local1, local2, linked],
            videoPhotoIDs: ["local-2"],
            videoDurationsByPhotoID: ["local-2": 12.5],
            livePhotoIDs: ["local-1"],
            photosController: controller,
            dayMemoryStore: store
        ) { text, photo in
            persisted.append((photo.id, text))
            store.saveLocalPhotoMemory(text, for: photo.id)
        }

        XCTAssertEqual(deck.orderedIDs, ["local-1", "local-2", "linked-1"])
        XCTAssertNil(deck.libraryPhotoID(for: "local-1", in: session.shelf))
        XCTAssertEqual(deck.libraryPhotoID(for: "linked-1", in: session.shelf), session.shelf.primaryPhotoID(for: existingLibraryID))

        XCTAssertEqual(deck.initialDraft(for: local1, actions: session.actions), "Morning light on the bridge.")
        deck.saveDraft("Updated harbor note.", for: local2)
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted[0].0, "local-2")
        XCTAssertEqual(persisted[0].1, "Updated harbor note.")
        XCTAssertEqual(deck.initialDraft(for: local2, actions: session.actions), "Updated harbor note.")

        let videoInfo: PhoneMediaPlaybackInfo? = deck.playbackInfo(for: local2)
        XCTAssertEqual(videoInfo?.kind, .video)
        XCTAssertEqual(videoInfo?.duration, 12.5)
        XCTAssertEqual(videoInfo?.photosLocalIdentifier, "synth-today-2")

        let liveInfo: PhoneMediaPlaybackInfo? = deck.playbackInfo(for: local1)
        XCTAssertEqual(liveInfo?.kind, .live)
        XCTAssertEqual(liveInfo?.photosLocalIdentifier, "synth-today-1")
        XCTAssertNil(deck.playbackInfo(for: linked))

        let loader: PhoneLocalPhotoImageLoader = deck.makeImageLoader(
            thumbnails: session.thumbnails,
            shelf: session.shelf
        )
        XCTAssertNil(loader.bestCachedImage("local-1"))
        let loaded: UIImage? = await loader.loadImage("local-1", 480)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(loader.bestCachedImage("local-1"))
        XCTAssertNotNil(controller.anyCachedThumbnail(forLocalIdentifier: "synth-today-1"))
    }

    func testRouterOpensRecentLocalPhotoRouteAndTracksViewingState() async throws {
        let provider = SyntheticRecentPhotosProvider(authorizationStatus: .authorized)
        let controller = RecentPhotosController(provider: provider)
        let store = RecentDayMemoryStore(persistsIn: nil)
        let photo = RecentLocalPhoto(
            id: "local-a",
            localAssetID: "synth-today-1",
            libraryPhotoID: "D0028",
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        let deck = PhoneRecentPhotoDeck(
            photos: [photo],
            photosController: controller,
            dayMemoryStore: store,
            onPersistDraft: { _, _ in }
        )

        let router = PhoneRouter()
        router.tab = .recent
        router.openRecentLocalPhoto("local-a", deck: deck)

        XCTAssertEqual(router.recentPath, [.recentLocalPhoto("local-a")])
        XCTAssertNotNil(router.recentLocalDeck)
        XCTAssertTrue(PhonePartnerActivityTracker.isViewingPhoto("local-a", on: router))
        XCTAssertTrue(PhonePartnerActivityTracker.isViewingPhoto("D0028", on: router))
        XCTAssertFalse(PhonePartnerActivityTracker.isViewingPhoto("D9999", on: router))
    }
}
