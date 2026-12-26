import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for `PhoneRecentPhotoDeck`, `PhoneRouter.openRecentLocalPhoto`,
/// `LiveRecentPhotosProvider` full-screen cache isolation & coalescing, and
/// `WritingPage.supplementaryCacheKey` (Product #19, PR #710 review fixes).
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

    private func waitForShelf(_ session: PhoneSession) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private func makeSolidCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.69, green: 0.29, blue: 0.18, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testDeckDeduplicatesOrdersResolvesLibraryPhotosAndPersistsDrafts() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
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
        XCTAssertNotNil(deck.bestCachedImage(for: "local-1", thumbnails: session.thumbnails, shelf: session.shelf))
        XCTAssertNotNil(controller.anyCachedThumbnail(forLocalIdentifier: "synth-today-1"))
    }

    /// Must-Fix #1 (sync cached cloudID path): updating and clearing a synced
    /// draft persists synchronously into `PhoneActions`, so immediate paging
    /// away/back or app backgrounding never resurrects stale text.
    func testSyncedCloudDraftUpdatesAndClearsSynchronouslyWithoutStaleResurrection() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .empty, startsStore: true)
        let provider = MockCloudDraftPhotosProvider(
            assets: [
                RecentSystemAsset(
                    localIdentifier: "loc-cloud-1",
                    cloudIdentifier: "cloud-id-1",
                    creationDate: Date(timeIntervalSince1970: 1_764_750_000)
                ),
            ],
            asyncCloudMap: ["loc-cloud-1": "cloud-id-1"]
        )
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()

        let store = RecentDayMemoryStore(persistsIn: nil)
        let photo = RecentLocalPhoto(
            id: "loc-cloud-1",
            localAssetID: "loc-cloud-1",
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        let deck = PhoneRecentPhotoDeck(
            photos: [photo],
            photosController: controller,
            dayMemoryStore: store,
            actions: session.actions
        )

        // 1. Initial write persists synchronously (no sleep / await).
        deck.saveDraft("Warm breeze by the pier.", for: photo)
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-id-1"), "Warm breeze by the pier.")
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "Warm breeze by the pier.")
        XCTAssertEqual(provider.asyncCloudLookupCalls, 0)

        // 2. Overwrite updates synchronously without resurrecting the earlier string.
        deck.saveDraft("Lanterns lit along the canal.", for: photo)
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-id-1"), "Lanterns lit along the canal.")
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "Lanterns lit along the canal.")

        // 3. Clearing erases both stores synchronously; immediate reopen stays empty.
        deck.saveDraft("", for: photo)
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-id-1"), "")
        XCTAssertEqual(store.localPhotoMemory(for: photo.id), "")
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "")
    }

    /// Must-Fix #1 (uncached async cloudID fallback): rapid autosave + final
    /// edit or clear cancels earlier in-flight lookups and re-reads latest
    /// text so an older task can never overwrite a newer edit or deletion.
    func testUncachedCloudLookupCancelsStaleSavesAndNeverResurrectsOlderDraft() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .empty, startsStore: true)
        let provider = MockCloudDraftPhotosProvider(
            assets: [
                RecentSystemAsset(
                    localIdentifier: "loc-uncached-1",
                    cloudIdentifier: nil,
                    creationDate: Date(timeIntervalSince1970: 1_764_750_000)
                ),
            ],
            asyncCloudMap: ["loc-uncached-1": "cloud-late-1"],
            lookupDelayNanoseconds: 30_000_000
        )
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()

        let store = RecentDayMemoryStore(persistsIn: nil)
        let photo = RecentLocalPhoto(
            id: "loc-uncached-1",
            localAssetID: "loc-uncached-1",
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        let deck = PhoneRecentPhotoDeck(
            photos: [photo],
            photosController: controller,
            dayMemoryStore: store,
            actions: session.actions
        )

        deck.saveDraft("Partial autosave...", for: photo)
        deck.saveDraft("Final committed memory.", for: photo)
        await deck.waitForPendingLookups()

        XCTAssertEqual(
            session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-late-1"),
            "Final committed memory."
        )

        // Rapid edit followed by clear must settle on empty, never resurrecting.
        deck.saveDraft("Temporary note.", for: photo)
        deck.saveDraft("", for: photo)
        await deck.waitForPendingLookups()

        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-late-1"), "")
        XCTAssertEqual(store.localPhotoMemory(for: photo.id), "")
    }

    /// Polish #4: if `saveRecentLocalPhotoDraft` graduates a local photo mid-deck
    /// (`.attachedToMediaItem`), the deck records its `mediaID` before clearing
    /// `dayMemoryStore` so paging away and back still shows the written memory.
    func testMidDeckGraduationRecordsMediaIDAndPreservesMemoryText() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let firstCard: ChapterCard = try XCTUnwrap(session.shelf.cards.first)
        let mediaID: String = try XCTUnwrap(
            firstCard.coverPhotoIDs.first ?? session.shelf.chapter(id: firstCard.id)?.orderedItems.first?.id
        )
        let context = session.container.mainContext
        let matched = try XCTUnwrap(
            try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID })).first
        )
        matched.photosLocalIdentifier = "loc-graduated-1"
        matched.photosCloudIdentifier = "cloud-graduated-1"
        try context.save()

        let provider = MockCloudDraftPhotosProvider(
            assets: [
                RecentSystemAsset(
                    localIdentifier: "loc-graduated-1",
                    cloudIdentifier: "cloud-graduated-1",
                    creationDate: Date(timeIntervalSince1970: 1_764_750_000)
                ),
            ],
            asyncCloudMap: ["loc-graduated-1": "cloud-graduated-1"]
        )
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()

        let store = RecentDayMemoryStore(persistsIn: nil)
        let photo = RecentLocalPhoto(
            id: "loc-graduated-1",
            localAssetID: "loc-graduated-1",
            libraryPhotoID: nil,
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        let deck = PhoneRecentPhotoDeck(
            photos: [photo],
            photosController: controller,
            dayMemoryStore: store,
            actions: session.actions
        )

        deck.saveDraft("Graduated straight into the chapter.", for: photo)
        XCTAssertEqual(deck.libraryPhotoID(for: photo.id, in: session.shelf), session.shelf.primaryPhotoID(for: mediaID))
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "Graduated straight into the chapter.")
    }

    /// Someone pauses under a photo that is already in the library, and types on
    /// while its cloud identifier is still being looked up. The page must not
    /// switch to the library photo with the words of the pause: the newer
    /// letters are only in the text field.
    func testTypingOnDuringTheLookupDoesNotSwitchToTheOlderWords() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let firstCard: ChapterCard = try XCTUnwrap(session.shelf.cards.first)
        let mediaID: String = try XCTUnwrap(
            firstCard.coverPhotoIDs.first ?? session.shelf.chapter(id: firstCard.id)?.orderedItems.first?.id
        )
        let context = session.container.mainContext
        let item: MediaItem = try XCTUnwrap(
            try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID })).first
        )
        item.photosCloudIdentifier = "cloud-typing-1"
        try context.save()
        let wordsBefore: String? = item.ownMemory?.text

        let day = Date(timeIntervalSince1970: 1_764_750_000)
        let controller = RecentPhotosController(provider: MockCloudDraftPhotosProvider(
            assets: [RecentSystemAsset(localIdentifier: "loc-typing-1", cloudIdentifier: nil, creationDate: day)],
            asyncCloudMap: ["loc-typing-1": "cloud-typing-1"],
            lookupDelayNanoseconds: 50_000_000
        ))
        await controller.prepareIfNeeded()
        let store = RecentDayMemoryStore(persistsIn: nil)
        let photo = RecentLocalPhoto(id: "loc-typing-1", localAssetID: "loc-typing-1", libraryPhotoID: nil, date: day)
        let deck = PhoneRecentPhotoDeck(
            photos: [photo], photosController: controller, dayMemoryStore: store, actions: session.actions
        )

        deck.saveDraft("Down by the", for: photo)
        deck.typingContinued(for: photo)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(deck.libraryPhotoID(for: photo.id, in: session.shelf), "the page switched under newer letters")
        XCTAssertEqual(item.ownMemory?.text, wordsBefore)
        XCTAssertEqual(store.localPhotoMemory(for: photo.id), "Down by the", "the words of the pause stay on the phone")

        deck.saveDraft("Down by the sea", for: photo)
        await deck.waitForPendingLookups()
        XCTAssertEqual(item.ownMemory?.text, "Down by the sea")
        XCTAssertNotNil(deck.libraryPhotoID(for: photo.id, in: session.shelf))
    }

    /// A pause of 1.2 seconds is not leaving the box. A Recent photo already in
    /// the library is no exception: its words stay an open draft.
    func testAPauseUnderARecentPhotoInTheLibraryDoesNotFinishTheWords() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let (deck, photo, item) = try await makePausedDeck(session)
        XCTAssertNil(item.ownMemory, "the test needs a photo without own words")

        deck.saveDraft("Half a sent", for: photo, stage: .pause)
        await deck.waitForPendingLookups()
        XCTAssertEqual(item.ownMemory?.text, "Half a sent", "the draft must survive a crash")
        XCTAssertEqual(session.actions.memoryFinishedCount[item.id] ?? 0, 0, "the pause finished the words")
        XCTAssertTrue(session.actions.isWriting(photoID: item.id))
        XCTAssertNil(deck.libraryPhotoID(for: photo.id, in: session.shelf), "the page would switch under the open box")
        XCTAssertTrue(deck.hasUnfinishedDraft(for: photo))

        deck.saveDraft("Half a sentence, finished.", for: photo)
        XCTAssertEqual(item.ownMemory?.text, "Half a sentence, finished.")
        XCTAssertEqual(session.actions.memoryFinishedCount[item.id], 1)
        XCTAssertFalse(session.actions.isWriting(photoID: item.id))
        XCTAssertNotNil(deck.libraryPhotoID(for: photo.id, in: session.shelf))
        XCTAssertFalse(deck.hasUnfinishedDraft(for: photo))
    }

    /// The background saved the words while the cloud identifier was looked up.
    /// Someone who leaves before the answer saves them again, as finished: a
    /// box set aside later would have nobody to end it.
    func testLeavingDuringTheLookupOfTheBackgroundFinishesTheWords() async throws {
        for leaves in [true, false] {
            let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
            await waitForShelf(session)
            let (deck, photo, item) = try await makePausedDeck(session)
            deck.saveDraft("By the sea", for: photo, stage: .background)
            XCTAssertTrue(deck.hasUnfinishedDraft(for: photo), "leaving has to save again")
            if leaves { deck.saveDraft("By the sea", for: photo) }
            await deck.waitForPendingLookups()
            XCTAssertEqual(item.ownMemory?.text, "By the sea")
            XCTAssertEqual(session.actions.isSetAside(photoID: item.id), !leaves)
            XCTAssertFalse(deck.hasUnfinishedDraft(for: photo))
        }
    }

    /// Paused, emptied, left: nothing of the sitting stays.
    func testAnEmptiedBoxUnderARecentPhotoLeavesNothingBehind() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        for pausesWhenEmpty in [false, true] {
            let (deck, photo, item) = try await makePausedDeck(session)
            deck.saveDraft("Half a sent", for: photo, stage: .pause)
            await deck.waitForPendingLookups()
            if pausesWhenEmpty { deck.saveDraft("", for: photo, stage: .pause) }
            deck.saveDraft("", for: photo)
            XCTAssertNil(item.ownMemory)
            XCTAssertFalse(session.actions.isWriting(photoID: item.id))
            XCTAssertEqual(session.actions.memoryFinishedCount[item.id] ?? 0, 0)
        }
    }

    /// The box shows a memory the photo already has, once its cloud identifier
    /// is known. Emptying it deletes that memory; a memory the box did not show stays.
    func testEmptyingTheBoxDeletesOnlyAMemoryItShowed() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        for shown in [true, false] {
            let (deck, photo, item) = try await makePausedDeck(session, storedWords: "By the river")
            let opened: String = shown ? "By the river" : ""
            deck.saveDraft("By the river, at dusk", for: photo, stage: .pause, openedWith: opened)
            await deck.waitForPendingLookups()
            XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "By the river, at dusk")
            deck.saveDraft("", for: photo, stage: .pause, openedWith: opened)
            XCTAssertEqual(item.ownMemory?.text, "By the river", "a pause must not delete a memory")
            deck.saveDraft("", for: photo, openedWith: opened)
            XCTAssertEqual(item.ownMemory?.text, shown ? nil : "By the river")
            XCTAssertFalse(session.actions.isWriting(photoID: item.id))
        }
    }

    /// Words that went to Daily only leave no trace on the photo, not even in
    /// the earlier versions, which the partner may see.
    func testDailyOnlyWordsUnderARecentPhotoAreTakenBackAtOnce() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        for stored in ["", "By the river"] {
            let (deck, photo, item) = try await makePausedDeck(session, storedWords: stored)
            deck.saveDraft("Only for the circle", for: photo, stage: .pause, openedWith: stored)
            await deck.waitForPendingLookups()
            XCTAssertEqual(item.ownMemory?.text, "Only for the circle")

            deck.saveDraft(stored, for: photo, stage: .takenBack, openedWith: stored)
            XCTAssertEqual(item.ownMemory?.text ?? "", stored)
            XCTAssertEqual(item.ownMemory?.revisions.contains { $0.text == "Only for the circle" } ?? false, false)
            XCTAssertFalse(session.actions.isWriting(photoID: item.id))
            XCTAssertFalse(deck.hasUnfinishedDraft(for: photo))
        }
    }

    /// A newer version came from the Mac after the pause. Taking the remark back
    /// must not replace it, nor count as finished writing.
    func testTakingBackDailyWordsKeepsANewerVersionFromElsewhere() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let (deck, photo, item) = try await makePausedDeck(session, storedWords: "By the river")
        deck.saveDraft("Only for the circle", for: photo, stage: .pause, openedWith: "By the river")
        await deck.waitForPendingLookups()
        item.ownMemory?.text = "By the river, from the Mac"
        try session.container.mainContext.save()

        deck.saveDraft("By the river", for: photo, stage: .takenBack, openedWith: "By the river")
        XCTAssertEqual(item.ownMemory?.text, "By the river, from the Mac")
        XCTAssertEqual(session.actions.memoryFinishedCount[item.id] ?? 0, 0)

        // The newer version came after the box was opened, before the first pause.
        deck.saveDraft("Only for the circle", for: photo, stage: .pause, openedWith: "By the river")
        deck.saveDraft("By the river", for: photo, stage: .takenBack, openedWith: "By the river")
        XCTAssertEqual(item.ownMemory?.text, "By the river, from the Mac")
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: "cloud-paused-1"), "", "the old words would be merged back")
    }

    /// The app died before the lookup ended: the newer words are only on this
    /// iPhone, and the box must open with them, not with the older memory.
    /// Words the memory has had already do not hide a newer one.
    func testWordsThatNeverReachedTheLibraryAreShownFirst() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let store = RecentDayMemoryStore(persistsIn: nil)
        let (deck, photo, item) = try await makePausedDeck(session, storedWords: "By the river", store: store)
        item.photosLocalIdentifier = "loc-paused-1"
        try session.container.mainContext.save()

        store.saveLocalPhotoMemory("By the river, at dusk", for: photo.id)
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "By the river, at dusk")
        store.saveLocalPhotoMemory("By the river", for: photo.id)
        item.ownMemory?.text = "Morning fog\n\nBy the river"
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "Morning fog\n\nBy the river")

        // The merged memory was edited since: the joined draft must not hide it.
        let own: Memory = try XCTUnwrap(item.ownMemory)
        session.container.mainContext.insert(MemoryRevision(
            text: own.text, editedBy: MomentsAccount.localID, baseRevision: own.revision, reason: "edit", memory: own
        ))
        own.text = "Clear skies"
        try session.container.mainContext.save()
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "Clear skies")

        // Known by its local identifier: saved at once, without the lookup.
        deck.saveDraft("At dusk", for: photo, stage: .pause)
        XCTAssertEqual(item.ownMemory?.text, "At dusk")
        XCTAssertEqual(store.localPhotoMemory(for: photo.id), "")
    }

    /// A library photo in no chapter, imported on the Mac: the iPhone knows it
    /// only by its cloud identifier. Its memory must not look lost.
    func testTheBoxFindsAMemoryOnceTheCloudIdentifierIsKnown() async throws {
        let session: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        await waitForShelf(session)
        let (deck, photo, _) = try await makePausedDeck(session, storedWords: "By the river")
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "")
        let found: Bool = await deck.findCloudIdentifier(for: photo)
        XCTAssertTrue(found)
        XCTAssertEqual(deck.initialDraft(for: photo, actions: session.actions), "By the river")
        let foundAgain: Bool = await deck.findCloudIdentifier(for: photo)
        XCTAssertFalse(foundAgain)
    }

    /// Photo D0028 of the demo library, seen from Recent before its cloud
    /// identifier has been looked up, with `storedWords` as its own memory.
    private func makePausedDeck(
        _ session: PhoneSession, storedWords: String = "", store: RecentDayMemoryStore? = nil
    ) async throws -> (deck: PhoneRecentPhotoDeck, photo: RecentLocalPhoto, item: MediaItem) {
        let context = session.container.mainContext
        let mediaID = "D0028"
        let item: MediaItem = try XCTUnwrap(
            try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID })).first
        )
        item.photosCloudIdentifier = "cloud-paused-1"
        if let own = item.ownMemory { context.delete(own) }
        try context.save()
        if !storedWords.isEmpty {
            context.insert(Memory(
                text: storedWords, author: .me, authorAccountID: MomentsAccount.localID,
                updatedBy: MomentsAccount.localID, mediaItem: item
            ))
            try context.save()
        }
        let day = Date(timeIntervalSince1970: 1_764_750_000)
        let controller = RecentPhotosController(provider: MockCloudDraftPhotosProvider(
            assets: [RecentSystemAsset(localIdentifier: "loc-paused-1", cloudIdentifier: nil, creationDate: day)],
            asyncCloudMap: ["loc-paused-1": "cloud-paused-1"]
        ))
        await controller.prepareIfNeeded()
        let photo = RecentLocalPhoto(id: "loc-paused-1", localAssetID: "loc-paused-1", libraryPhotoID: nil, date: day)
        let deck = PhoneRecentPhotoDeck(
            photos: [photo], photosController: controller,
            dayMemoryStore: store ?? RecentDayMemoryStore(persistsIn: nil), actions: session.actions
        )
        return (deck, photo, item)
    }

    /// Must-Fix #2: full-screen local paging images (> 600 px) use a dedicated
    /// bounded 48 MB cache, never thrashing the 16 MB grid thumbnail cache,
    /// prepare off-main for display, coalesce concurrent loads, and evict on
    /// memory warnings.
    func testFullScreenCacheIsolatesGridThumbnailsCoalescesRequestsAndEvictsOnWarning() async throws {
        let gridImage: CGImage = try makeSolidCGImage(width: 120, height: 120)
        let fullScreenImage: CGImage = try makeSolidCGImage(width: 2048, height: 1536)
        let mockSource = MockCoalescingPhotosSource(
            gridImage: gridImage,
            fullScreenImage: fullScreenImage,
            delayNanoseconds: 35_000_000
        )
        let center = NotificationCenter()
        let provider = LiveRecentPhotosProvider(source: mockSource, notificationCenter: center)

        XCTAssertEqual(provider.thumbnailCacheTotalCostLimit, 16 * 1024 * 1024)
        XCTAssertEqual(provider.fullScreenCacheTotalCostLimit, 48 * 1024 * 1024)

        let gridSize = CGSize(width: 120, height: 120)
        let fullSize = CGSize(width: 2048, height: 2048)

        // Populate grid tile in the 16 MB thumbnail cache.
        _ = await provider.thumbnail(forLocalIdentifier: "loc-grid", pixelSize: gridSize)
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-grid", pixelSize: gridSize))

        // Coalesce 3 concurrent loads for the same full-screen photo into 1 decode.
        async let firstLoad = provider.thumbnail(forLocalIdentifier: "loc-fs-1", pixelSize: fullSize)
        async let secondLoad = provider.thumbnail(forLocalIdentifier: "loc-fs-1", pixelSize: fullSize)
        async let thirdLoad = provider.thumbnail(forLocalIdentifier: "loc-fs-1", pixelSize: fullSize)
        let (img1, img2, img3) = await (firstLoad, secondLoad, thirdLoad)
        XCTAssertNotNil(img1)
        XCTAssertNotNil(img2)
        XCTAssertNotNil(img3)
        XCTAssertEqual(mockSource.callCount(for: "loc-fs-1"), 1, "concurrent full-screen loads must coalesce into one PhotoKit decode")

        // Load two more 2048x1536 full-screen neighbors (~38 MB total > 16 MB grid limit).
        _ = await provider.thumbnail(forLocalIdentifier: "loc-fs-2", pixelSize: fullSize)
        _ = await provider.thumbnail(forLocalIdentifier: "loc-fs-3", pixelSize: fullSize)

        // Grid tile MUST remain intact and all 3 full-screen images stay cached.
        XCTAssertNotNil(
            provider.cachedThumbnail(forLocalIdentifier: "loc-grid", pixelSize: gridSize),
            "full-screen paging images must not evict Recent grid thumbnails"
        )
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-fs-1", pixelSize: fullSize))
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-fs-2", pixelSize: fullSize))
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "loc-fs-3", pixelSize: fullSize))
        XCTAssertNotNil(provider.anyCachedThumbnail(forLocalIdentifier: "loc-fs-1"))

        // Memory warning evicts BOTH caches.
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await Task.yield()
        XCTAssertNil(provider.cachedThumbnail(forLocalIdentifier: "loc-grid", pixelSize: gridSize))
        XCTAssertNil(provider.cachedThumbnail(forLocalIdentifier: "loc-fs-1", pixelSize: fullSize))
        XCTAssertNil(provider.anyCachedThumbnail(forLocalIdentifier: "loc-fs-1"))
    }

    func testPhotoEditInvalidatesInFlightRequestBeforeItCanRefillCache() async throws {
        let imageA = try makeSolidCGImage(width: 120, height: 120)
        let imageB = try makeSolidCGImage(width: 121, height: 121)
        let source = DelayedEditPhotosSource(imageA: imageA, imageB: imageB)
        let provider = LiveRecentPhotosProvider(source: source, notificationCenter: NotificationCenter())
        let observation = provider.observeChanges { }
        let size = CGSize(width: 120, height: 120)

        let first = Task { await provider.thumbnail(forLocalIdentifier: "edited", pixelSize: size) }
        await source.waitForFirstRequest()
        source.emitEdit()
        await Task.yield()
        let replacement = await provider.thumbnail(forLocalIdentifier: "edited", pixelSize: size)
        source.releaseFirst()
        _ = await first.value

        XCTAssertEqual(replacement?.cgImage?.width, 121)
        XCTAssertEqual(provider.cachedThumbnail(forLocalIdentifier: "edited", pixelSize: size)?.cgImage?.width, 121)
        observation?.invalidate()

        let deletedSource = DelayedEditPhotosSource(imageA: imageA, imageB: imageB)
        let deletedProvider = LiveRecentPhotosProvider(source: deletedSource, notificationCenter: NotificationCenter())
        let deletedObservation = deletedProvider.observeChanges { }
        let deletedRequest = Task { await deletedProvider.thumbnail(forLocalIdentifier: "deleted", pixelSize: size) }
        await deletedSource.waitForFirstRequest()
        deletedSource.emitDelete()
        await Task.yield()
        deletedSource.releaseFirst()
        let deletedResult = await deletedRequest.value
        XCTAssertNil(deletedResult)
        XCTAssertNil(deletedProvider.cachedThumbnail(forLocalIdentifier: "deleted", pixelSize: size))
        deletedObservation?.invalidate()
    }

    /// Must-Fix #3 + Polish #4: `WritingPage.supplementaryCacheKey` uses
    /// `activeLibraryPhotoID` when inside a `localDeck`, and popping the local
    /// photo route releases `PhoneRouter.recentLocalDeck`.
    func testRouterReleasesLocalDeckOnPopAndSupplementaryKeyUsesLibraryID() async throws {
        XCTAssertEqual(
            WritingPage.supplementaryCacheKey(activeLibraryPhotoID: "D0028", activePhotoID: "synth-yesterday-1"),
            "D0028"
        )
        XCTAssertEqual(
            WritingPage.supplementaryCacheKey(activeLibraryPhotoID: nil, activePhotoID: "synth-today-1"),
            "synth-today-1"
        )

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

        router.recentPath.removeAll()
        XCTAssertNil(router.recentLocalDeck, "popping the last local photo route must release recentLocalDeck")
    }
}

@MainActor
private final class MockCloudDraftPhotosProvider: RecentPhotosProvider {
    var authorizationStatus: RecentPhotoAuthorization = .authorized
    let assets: [RecentSystemAsset]
    let asyncCloudMap: [String: String]
    let lookupDelayNanoseconds: UInt64
    private(set) var asyncCloudLookupCalls = 0

    init(
        assets: [RecentSystemAsset],
        asyncCloudMap: [String: String],
        lookupDelayNanoseconds: UInt64 = 0
    ) {
        self.assets = assets
        self.asyncCloudMap = asyncCloudMap
        self.lookupDelayNanoseconds = lookupDelayNanoseconds
    }

    func requestAuthorization() async -> RecentPhotoAuthorization { authorizationStatus }
    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] { Array(assets.prefix(limit)) }
    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? { nil }
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? { nil }
    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? { nil }
    func presentLimitedLibraryPicker() {}
    func openAppSettings() {}

    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        asyncCloudLookupCalls += 1
        if lookupDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: lookupDelayNanoseconds)
        }
        var result: [String: String] = [:]
        for id in localIdentifiers {
            if let mapped = asyncCloudMap[id] {
                result[id] = mapped
            }
        }
        return result
    }
}

private final class MockCoalescingPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    let gridImage: CGImage
    let fullScreenImage: CGImage
    let delayNanoseconds: UInt64

    init(gridImage: CGImage, fullScreenImage: CGImage, delayNanoseconds: UInt64) {
        self.gridImage = gridImage
        self.fullScreenImage = fullScreenImage
        self.delayNanoseconds = delayNanoseconds
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        DeckTestNoOpObservation()
    }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.lock()
        counts[localIdentifier, default: 0] += 1
        lock.unlock()
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return max(targetSize.width, targetSize.height) > LiveRecentPhotosProvider.fullScreenThresholdPixels
            ? fullScreenImage
            : gridImage
    }

    func callCount(for localIdentifier: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[localIdentifier] ?? 0
    }
}

private final class DelayedEditPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private let lock = NSLock()
    private let imageA: CGImage
    private let imageB: CGImage
    private var firstContinuation: CheckedContinuation<CGImage?, Never>?
    private var firstStarted = false
    private var edited = false

    init(imageA: CGImage, imageB: CGImage) {
        self.imageA = imageA
        self.imageB = imageB
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        lock.lock(); changeHandler = handler; lock.unlock()
        return ChangeObservation { [weak self] in
            self?.lock.lock(); self?.changeHandler = nil; self?.lock.unlock()
        }
    }
    private var changeHandler: (@Sendable (PhotosChangeEvent) -> Void)?
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.lock()
        if !firstStarted {
            firstStarted = true
            lock.unlock()
            return await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                lock.lock()
                firstContinuation = continuation
                lock.unlock()
            }
        }
        let current = edited
        lock.unlock()
        return current ? imageB : imageA
    }

    func waitForFirstRequest() async {
        while true {
            lock.lock(); let ready = firstStarted && firstContinuation != nil; lock.unlock()
            if ready { return }
            await Task.yield()
        }
    }

    func emitEdit() {
        lock.lock(); edited = true; let handler = changeHandler; lock.unlock()
        handler?(PhotosChangeEvent(contentChangedLocalIdentifiers: ["edited"]))
    }

    func emitDelete() {
        lock.lock(); let handler = changeHandler; lock.unlock()
        handler?(PhotosChangeEvent(deletedLocalIdentifiers: ["deleted"]))
    }

    func releaseFirst() {
        lock.lock(); let continuation = firstContinuation; firstContinuation = nil; lock.unlock()
        continuation?.resume(returning: imageA)
    }
}

private final class ChangeObservation: PhotosChangeObservation {
    private let onInvalidate: () -> Void
    init(onInvalidate: @escaping () -> Void) { self.onInvalidate = onInvalidate }
    func invalidate() { onInvalidate() }
}

private final class DeckTestNoOpObservation: PhotosChangeObservation {
    func invalidate() {}
}
