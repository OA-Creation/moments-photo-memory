import AVFoundation
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Item 85 Wave 2 Package P9 (`85-P9`):
/// - `A-12` (with owner default-sound-ON mandate & Item 90 Option 1 uncropped
///   `.scaledToFit()` layout): audio session lifecycle, PhotoKit local/cloud
///   resolution, partner preview-only video fallback, duration badges, and
///   fullscreen/zoom/paging gesture safety;
/// - `A-11`: `Recent` pre-import cloud draft persistence (`LocalDecision` +
///   `CollectionMemory`), auto-reconciliation into `MediaItem.memories`,
///   synced day `CollectionMemory`, and synced `moments.recent.readActivityIDs`;
/// - `A-14`: `Recent` `+N` day group full-photo access;
/// - `A-15`: `PhoneRootView` all-tab partner memory/reply arrival toast & routing.
@MainActor
final class PhoneMediaAndRecentEvolutionP9Tests: XCTestCase {
    // MARK: - A-12: Default Sound ON & AVAudioSession Lifecycle

    func testAudioSessionDefaultsToSoundOnAndDeactivatesPolitely() {
        XCTAssertFalse(
            PhoneMediaAudioSessionController.defaultIsMuted,
            "Owner mandate: iPhone video & Live Photo playback must default to UNMUTED (sound ON)"
        )

        let backend = P9MockAudioSessionBackend()
        let controller = PhoneMediaAudioSessionController(backend: backend)
        let videoController = PhoneVideoPlaybackController(audioSession: controller)
        XCTAssertFalse(videoController.isMuted, "Video playback controller must initialize unmuted by default")

        // Unmuted playback uses .playback so audio plays immediately.
        controller.activateForPlayback(isMuted: false)
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(controller.currentCategory, .playback)
        XCTAssertEqual(backend.categoryCalls.last?.category, .playback)
        XCTAssertEqual(backend.categoryCalls.last?.mode, .moviePlayback)
        XCTAssertEqual(backend.activeCalls.last?.active, true)

        // Muting switches to .ambient with .mixWithOthers to respect background audio.
        controller.updateMuteState(isMuted: true)
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertEqual(controller.currentCategory, .ambient)
        XCTAssertEqual(backend.categoryCalls.last?.category, .ambient)
        XCTAssertTrue(backend.categoryCalls.last?.options.contains(.mixWithOthers) == true)

        // Unmuting returns cleanly to .playback.
        controller.updateMuteState(isMuted: false)
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertEqual(controller.currentCategory, .playback)
        XCTAssertEqual(backend.categoryCalls.last?.category, .playback)

        // Deactivating notifies other audio sessions so music/podcasts resume politely.
        controller.deactivateIfNeeded()
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(backend.activeCalls.last?.active, false)
        XCTAssertEqual(backend.activeCalls.last?.options, .notifyOthersOnDeactivation)

        // Repeated deactivation is a safe no-op.
        let callsBeforeSecondDeactivate: Int = backend.activeCalls.count
        controller.deactivateIfNeeded()
        AudioSessionOrder.shared.waitForEarlier()
        XCTAssertEqual(backend.activeCalls.count, callsBeforeSecondDeactivate)
    }

    // MARK: - A-12 + Item 90 Option 1: Uncropped Layout, Gestures & Duration Formatting

    func testOption1LayoutMetricsUseAspectFitAndCompactTypingHeader() {
        XCTAssertTrue(WritingMediaLayoutMetrics.usesAspectFit)

        let regularHeader: CGFloat = WritingMediaLayoutMetrics.typingHeaderHeight(
            containerHeight: 844,
            isAccessibilitySize: false
        )
        let ax5Header: CGFloat = WritingMediaLayoutMetrics.typingHeaderHeight(
            containerHeight: 844,
            isAccessibilitySize: true
        )
        XCTAssertGreaterThanOrEqual(regularHeader, 104)
        XCTAssertLessThanOrEqual(regularHeader, 176)
        XCTAssertLessThanOrEqual(ax5Header, regularHeader)

        let minReadingViewport: CGFloat = WritingMediaLayoutMetrics.readingMinPhotoViewportHeight(containerHeight: 844)
        XCTAssertGreaterThanOrEqual(minReadingViewport, 150)
    }

    func testMediaViewerGesturePolicyPreservesLeadingEdgePopAndHandlesPagingAndZoom() {
        // Leading-edge horizontal drags (< 36pt) MUST be ignored so UIKit's
        // interactive pop gesture always wins cleanly.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.lockDragAxis(
                leadingEdgeDistance: 12,
                translation: CGSize(width: 24, height: 2),
                canPageHorizontally: true
            ),
            .ignored
        )

        // Downward vertical drag locks to vertical dismiss.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.lockDragAxis(
                leadingEdgeDistance: 180,
                translation: CGSize(width: 4, height: 30),
                canPageHorizontally: true
            ),
            .verticalDismiss
        )

        // Mid-screen horizontal drag locks to paging when sibling photos exist.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.lockDragAxis(
                leadingEdgeDistance: 180,
                translation: CGSize(width: -28, height: 3),
                canPageHorizontally: true
            ),
            .horizontalPage
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.lockDragAxis(
                leadingEdgeDistance: 180,
                translation: CGSize(width: -28, height: 3),
                canPageHorizontally: false
            ),
            .ignored
        )

        // Paging direction respects LTR and RTL.
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageStep(translationX: -120, velocityX: -200, containerWidth: 390, isRightToLeft: false),
            1
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageStep(translationX: 120, velocityX: 200, containerWidth: 390, isRightToLeft: false),
            -1
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageStep(translationX: 120, velocityX: 200, containerWidth: 390, isRightToLeft: true),
            1
        )
        XCTAssertEqual(
            PhoneMediaViewerGesturePolicy.pageStep(translationX: 18, velocityX: 40, containerWidth: 390, isRightToLeft: false),
            0
        )

        // Zoom clamping (pan bounds belong to the system zoom container,
        // see PhoneNativeZoomScrollViewTests).
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.clampedScale(0.4), 1.0)
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.clampedScale(9.0), 4.0)
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.settledScale(1.03), 1.0)
        XCTAssertEqual(PhoneMediaViewerGesturePolicy.settledScale(2.0), 2.0)
    }

    func testMediaDurationFormattingAndGridBadges() throws {
        XCTAssertNil(PhoneMediaDurationFormat.text(for: nil))
        XCTAssertNil(PhoneMediaDurationFormat.text(for: 0))
        XCTAssertNil(PhoneMediaDurationFormat.text(for: -3))
        XCTAssertEqual(PhoneMediaDurationFormat.text(for: 0.4), "0:01")
        XCTAssertEqual(PhoneMediaDurationFormat.text(for: 14.2), "0:14")
        XCTAssertEqual(PhoneMediaDurationFormat.text(for: 75.0), "1:15")
        XCTAssertEqual(PhoneMediaDurationFormat.text(for: 3_661.0), "1:01:01")

        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let context = session.container.mainContext
        let videoItem = MediaItem(id: "vid-1", kind: .video, source: .photos, duration: 14.2)
        let liveItem = MediaItem(id: "live-1", kind: .live, source: .photos)
        context.insert(videoItem)
        context.insert(liveItem)
        try context.save()

        XCTAssertEqual(session.actions.mediaDuration(for: "vid-1") ?? 0, 14.2, accuracy: 0.01)
        XCTAssertFalse(session.actions.isLivePhoto(for: "vid-1"))
        XCTAssertTrue(session.actions.isLivePhoto(for: "live-1"))
    }

    // MARK: - A-12: Zero-Data Local/Cloud PhotoKit Resolution & Partner Preview Fallback

    func testMediaPlaybackResolutionSupportsCloudMappingAndPartnerPreviewFallback() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let context = session.container.mainContext

        // Own video imported on Mac (no localID on iPhone, only synced cloudID).
        let ownMacVideo = MediaItem(
            id: "own-mac-video",
            kind: .video,
            source: .file,
            duration: 18.0,
            photosCloudIdentifier: "cloud-vid-42"
        )
        ownMacVideo.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownMacVideo.ownerAccountID = MomentsAccount.localID

        // Own Live Photo imported on Mac.
        let ownLivePhoto = MediaItem(
            id: "own-mac-live",
            kind: .live,
            source: .file,
            photosCloudIdentifier: "cloud-live-99"
        )
        ownLivePhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownLivePhoto.ownerAccountID = MomentsAccount.localID

        // Partner shared video with only a synced still preview frame.
        let partnerVideo = MediaItem(
            id: "partner-video",
            kind: .video,
            source: .file,
            duration: 24.0
        )
        partnerVideo.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerVideo.ownerAccountID = "partner-account-id"

        context.insert(ownMacVideo)
        context.insert(ownLivePhoto)
        context.insert(partnerVideo)
        try context.save()

        session.actions.checkLocalPhotoPresence = { _ in false }
        session.actions.resolveCloudToLocalPhotoID = { cloudIDs in
            var result: [String: String] = [:]
            for id in cloudIDs {
                if id == "cloud-vid-42" { result[id] = "iphone-local-vid-42" }
                if id == "cloud-live-99" { result[id] = "iphone-local-live-99" }
            }
            return result
        }

        let ownVideoInfo = try XCTUnwrap(session.actions.mediaPlaybackInfo(for: "own-mac-video"))
        let resolvedVideoLocal = await session.actions.resolveLocalPhotosAssetIdentifier(for: ownVideoInfo)
        XCTAssertEqual(resolvedVideoLocal, "iphone-local-vid-42")
        XCTAssertEqual(
            PhoneMediaPlaybackMode.resolve(info: ownVideoInfo, resolvedLocalIdentifier: resolvedVideoLocal),
            .playableVideo(localIdentifier: "iphone-local-vid-42")
        )

        let ownLiveInfo = try XCTUnwrap(session.actions.mediaPlaybackInfo(for: "own-mac-live"))
        let resolvedLiveLocal = await session.actions.resolveLocalPhotosAssetIdentifier(for: ownLiveInfo)
        XCTAssertEqual(resolvedLiveLocal, "iphone-local-live-99")
        XCTAssertEqual(
            PhoneMediaPlaybackMode.resolve(info: ownLiveInfo, resolvedLocalIdentifier: resolvedLiveLocal),
            .playableLivePhoto(localIdentifier: "iphone-local-live-99")
        )

        let partnerVideoInfo = try XCTUnwrap(session.actions.mediaPlaybackInfo(for: "partner-video"))
        let resolvedPartnerLocal = await session.actions.resolveLocalPhotosAssetIdentifier(for: partnerVideoInfo)
        XCTAssertNil(resolvedPartnerLocal)
        XCTAssertEqual(
            PhoneMediaPlaybackMode.resolve(info: partnerVideoInfo, resolvedLocalIdentifier: resolvedPartnerLocal),
            .previewOnlyVideo
        )
    }

    // MARK: - A-11: Pre-Import Cloud Draft Sync, Auto-Graduation, Day CollectionMemory & Synced Read State

    func testRecentPreImportDraftPersistsToLocalDecisionAndOwnZoneAndGraduatesWhenMediaItemArrives() async throws {
        var recordedSaves: [Set<SyncRecordKey>] = []
        var recordedDeletes: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: nil,
            startsStore: false,
            onLocalSave: { saved, deleted in
                recordedSaves.append(saved)
                recordedDeletes.append(deleted)
            }
        )
        let context = session.container.mainContext
        let cloudID = "cloud-fresh-2min-photo"
        let expectedDecisionKey = RecentSyncKeys.draftKey(forCloudID: cloudID)
        XCTAssertEqual(expectedDecisionKey, "moments.recent.draft.cloud-fresh-2min-photo")

        // 1. User writes a memory on a newly shot photo not yet imported into MediaItem.
        let outcome = session.actions.saveRecentLocalPhotoDraft(
            "Fresh coffee on the balcony two minutes ago.",
            localIdentifier: "local-fresh-1",
            cloudIdentifier: cloudID
        )
        XCTAssertEqual(outcome, .savedSyncedDraft(cloudID: cloudID))
        XCTAssertEqual(
            session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID),
            "Fresh coffee on the balcony two minutes ago."
        )

        // Verify persisted in SwiftData LocalDecision under standardized key.
        let decisionDescriptor = FetchDescriptor<LocalDecision>(
            predicate: #Predicate<LocalDecision> { $0.key == expectedDecisionKey }
        )
        let storedDecision = try XCTUnwrap(try context.fetch(decisionDescriptor).first)
        XCTAssertEqual(
            LibraryDecisions.decode(storedDecision.value) as? String,
            "Fresh coffee on the balcony two minutes ago."
        )

        // Verify own-zone CollectionMemory mirror was reported to onLocalSave.
        XCTAssertTrue(
            recordedSaves.contains { keys in keys.contains(where: { $0.type == .collectionMemory }) },
            "Pre-import draft must trigger onLocalSave for moments-own sync"
        )

        // 2. Later, Mac imports the photo and syncs MediaItem with matching photosCloudIdentifier.
        let syncedPhoto = MediaItem(
            id: "synced-media-1",
            kind: .photo,
            source: .file,
            photosCloudIdentifier: cloudID
        )
        syncedPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        syncedPhoto.ownerAccountID = MomentsAccount.localID
        context.insert(syncedPhoto)
        try context.save()

        let graduated = session.actions.reconcilePendingRecentDrafts()
        XCTAssertEqual(graduated, ["synced-media-1"])
        XCTAssertEqual(syncedPhoto.ownMemory?.text, "Fresh coffee on the balcony two minutes ago.")
        XCTAssertEqual(session.actions.recentLocalPhotoDraft(forCloudIdentifier: cloudID), "")
        XCTAssertTrue((try context.fetch(decisionDescriptor)).isEmpty, "Graduated LocalDecision draft should be cleaned up")
        XCTAssertTrue(
            recordedSaves.contains { keys in keys.contains(where: { $0.type == .memory }) },
            "Graduated Memory must be queued via onLocalSave"
        )
        XCTAssertTrue(
            recordedDeletes.contains { keys in keys.contains(where: { $0.type == .collectionMemory }) },
            "Cleaned-up draft mirror should report deletion"
        )
    }

    /// A text that must stay private shows on the page beside a typed one: its
    /// words may not move into the typed one, which can be shared.
    func testAnEditStaysInTheTextThatWasShown() async throws {
        // The shelf is built from the replica, which is off in unit tests.
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built = await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
        XCTAssertTrue(built)
        let context = session.container.mainContext
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for day in ["2026-12-11", "2026-08-14"] {
            context.insert(CollectionMemory(id: "typed-\(day)", scope: .day, scopeKey: day, text: "Typed", createdAt: start))
            context.insert(CollectionMemory(id: "made-\(day)", scope: .day, scopeKey: day, text: "Made", createdAt: start.addingTimeInterval(60), sourceNoteID: "n1"))
        }
        try context.save()
        func rows(_ day: String) throws -> [String: String] {
            let all: [CollectionMemory] = try context.fetch(FetchDescriptor<CollectionMemory>()).filter { $0.scopeKey == day }
            return Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.text) })
        }

        func source(_ day: String, _ text: String) throws -> String? {
            try context.fetch(FetchDescriptor<CollectionMemory>()).first { $0.scopeKey == day && $0.text == text }?.sourceNoteID
        }

        let recent = "2026-12-11", chapter = "2026-08-14"
        XCTAssertEqual(session.actions.recentDayMemories()[recent], "Made")
        let opened: EditedCollectionMemory = session.actions.editedDayMemory(for: recent)
        XCTAssertEqual(opened.id, "typed-\(recent)", "Words about a photo go where the photo goes: Recent never adds to them")
        XCTAssertTrue(session.actions.saveRecentDayMemory("Typed, changed", for: recent, edited: opened))
        XCTAssertEqual(try rows(recent), ["typed-\(recent)": "Typed, changed", "made-\(recent)": "Made"], "The other text stays")
        XCTAssertEqual(try source(recent, "Typed, changed"), SourceNotes.unknown)

        let inChapter = EditedCollectionMemory(id: "made-\(chapter)", sourceNoteID: "n1")
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: chapter, text: "Made, changed", edited: inChapter, chapterID: "t"))
        XCTAssertEqual(try rows(chapter), ["typed-\(chapter)": "Typed", "made-\(chapter)": "Made, changed"])

        // Taken back on another device while the editor is open: the words
        // become one new text, which still names its source.
        for gone in try context.fetch(FetchDescriptor<CollectionMemory>()) where [opened.id, inChapter.id].contains(gone.id) { context.delete(gone) }
        try context.save()
        for text in ["Kept", "Kept, again"] {
            XCTAssertTrue(session.actions.saveRecentDayMemory(text, for: recent, edited: opened))
            XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: chapter, text: text, edited: inChapter, chapterID: "t"))
        }
        XCTAssertEqual(try rows(recent), ["made-\(recent)": "Made", opened.newID: "Kept, again"])
        XCTAssertEqual(try source(recent, "Kept, again"), SourceNotes.unknown)
        XCTAssertEqual(try rows(chapter), ["typed-\(chapter)": "Typed", inChapter.newID: "Kept, again"])
        XCTAssertEqual(try source(chapter, "Kept, again"), "kept:n1,trip:t")
        XCTAssertTrue(session.actions.saveRecentDayMemory("", for: recent, edited: opened))
        XCTAssertEqual(try rows(recent), ["made-\(recent)": "Made"], "Clearing takes only the opened text")

        // Words of a chapter's page, whoever sees it: Recent starts its own.
        context.insert(CollectionMemory(scope: .day, scopeKey: "2026-12-10", text: "In a chapter", sourceNoteID: SourceNotes.chapters(["t"])))
        try context.save()
        XCTAssertNil(session.actions.editedDayMemory(for: "2026-12-10").id)
        // A tap on a shared chapter's line, on a private chapter's page.
        let line = try XCTUnwrap(try context.fetch(FetchDescriptor<CollectionMemory>()).first { $0.text == "In a chapter" })
        let tapped = EditedCollectionMemory(id: line.id, sourceNoteID: line.sourceNoteID)
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: "2026-12-10", text: "With a secret", edited: tapped, chapterID: "private"))
        XCTAssertEqual(try source("2026-12-10", "With a secret"), SourceNotes.chapters(["private", "t"]))
        XCTAssertEqual(EditedCollectionMemory(id: "gone").source(inChapter: "t"), SourceNotes.unknown, "It went on with words of an unknown chapter")
        XCTAssertEqual(EditedCollectionMemory().source(inChapter: "t"), SourceNotes.chapters(["t"]))
        XCTAssertTrue(CollectionMemory.isTyped(SourceNotes.chapters(["t"]), inChapter: "t"))
        for other in [nil, SourceNotes.unknown, "n1", SourceNotes.chapters(["s"]), SourceNotes.chapters(["s", "t"])] as [String?] {
            XCTAssertFalse(CollectionMemory.isTyped(other, inChapter: "t"), other ?? "none")
        }
    }

    /// Words kept on this phone only name their source, or say that it is not
    /// known: saved later, they never become a text the partner may get.
    func testADaysCopyOnThisPhoneKeepsItsSource() throws {
        let suite = "moments.tests.day-copies"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        // From an earlier version: every save left a copy.
        defaults.set(["d1": "Saved", "d2": "Differs"], forKey: RecentDayMemoryStore.dayMemoriesDefaultsKey)
        var store = RecentDayMemoryStore(persistsIn: defaults)
        store.forgetCopies(of: ["d1": "Saved", "d2": "Other"])
        XCTAssertEqual(store.dayMemories, ["d2": "Differs"], "Only a copy of saved words goes")

        store.saveDayMemory("Made", for: "d3", source: "kept:n1")
        store.saveDayMemory("Typed", for: "d4", source: nil)
        store = RecentDayMemoryStore(persistsIn: defaults)
        let none = EditedCollectionMemory()
        XCTAssertEqual(store.edited(for: "d1", saved: none).sourceNoteID, nil)
        XCTAssertEqual(store.edited(for: "d2", saved: none).sourceNoteID, "kept:unknown")
        XCTAssertEqual(store.edited(for: "d3", saved: none).sourceNoteID, "kept:n1")
        XCTAssertEqual(store.edited(for: "d4", saved: none).sourceNoteID, nil)
        let shown = EditedCollectionMemory(id: "row", sourceNoteID: "n2")
        XCTAssertEqual(store.edited(for: "d3", saved: shown), shown, "A saved text goes first")

        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        XCTAssertTrue(session.actions.saveRecentDayMemory("Differs, changed", for: "d2", edited: store.edited(for: "d2", saved: none)))
        XCTAssertTrue(session.actions.saveRecentDayMemory("Typed in Recent", for: "d5"))
        let rows: [CollectionMemory] = try session.container.mainContext.fetch(FetchDescriptor<CollectionMemory>())
        XCTAssertEqual(rows.map(\.sourceNoteID), ["kept:unknown", "kept:unknown"], "Words in no chapter stay with the writer")
    }

    func testRecentDayMemoryAndReadStateSyncViaSwiftData() async throws {
        var recordedSaves: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: nil,
            startsStore: false,
            onLocalSave: { saved, _ in recordedSaves.append(saved) }
        )
        let context = session.container.mainContext

        // Day memory persists into real CollectionMemory(scope: .day) and notifies sync.
        XCTAssertTrue(session.actions.saveRecentDayMemory("Warm evening walk by the harbor.", for: "2026-12-11"))
        XCTAssertEqual(session.actions.recentDayMemories()["2026-12-11"], "Warm evening walk by the harbor.")
        XCTAssertTrue(recordedSaves.contains { $0.contains(where: { $0.type == .collectionMemory }) })

        let dayScope = NoteMemoryScope.day.rawValue
        let dayRows = try context.fetch(FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == dayScope && $0.scopeKey == "2026-12-11" }
        ))
        XCTAssertEqual(dayRows.count, 1)
        XCTAssertEqual(dayRows.first?.text, "Warm evening walk by the harbor.")

        // Partner activity read state persists monotonically in LocalDecision under moments.recent.readActivityIDs.
        XCTAssertTrue(session.actions.syncedReadActivityIDs().isEmpty)
        XCTAssertTrue(session.actions.markRecentActivitiesRead(["mem-p1", "reply-p2"]))
        XCTAssertEqual(session.actions.syncedReadActivityIDs(), ["mem-p1", "reply-p2"])
        XCTAssertTrue(session.actions.markRecentActivitiesRead(["mem-p3"]))
        XCTAssertEqual(session.actions.syncedReadActivityIDs(), ["mem-p1", "reply-p2", "mem-p3"])

        let readKey = RecentSyncKeys.readActivityIDsKey
        let readRow = try XCTUnwrap(try context.fetch(FetchDescriptor<LocalDecision>(
            predicate: #Predicate<LocalDecision> { $0.key == readKey }
        )).first)
        XCTAssertEqual(LibraryDecisions.decode(readRow.value) as? [String], ["mem-p1", "mem-p3", "reply-p2"])
    }

    func testLiveRecentPhotosProviderCarriesCloudIDDurationAndLivePhotoMetadata() async {
        let source = P9MockPhotosAssetSource()
        let baseDate = Date(timeIntervalSince1970: 1_764_750_000)
        source.candidates = [
            PhotosLibraryCandidate(localIdentifier: "vid-loc", creationDate: baseDate.addingTimeInterval(120)),
            PhotosLibraryCandidate(localIdentifier: "live-loc", creationDate: baseDate),
        ]
        source.descriptorsByID = [
            "vid-loc": PhotosAssetDescriptor(
                localIdentifier: "vid-loc",
                cloudIdentifier: "cloud-vid-1",
                creationDate: baseDate.addingTimeInterval(120),
                mediaType: .video,
                duration: 27.4,
                pixelWidth: 1920,
                pixelHeight: 1080
            ),
            "live-loc": PhotosAssetDescriptor(
                localIdentifier: "live-loc",
                cloudIdentifier: "cloud-live-1",
                creationDate: baseDate,
                mediaType: .image,
                mediaSubtypes: [.live],
                pixelWidth: 4032,
                pixelHeight: 3024
            ),
        ]

        let provider = LiveRecentPhotosProvider(source: source)
        let fetched = await provider.fetchRecentAssets(limit: 10)
        XCTAssertEqual(fetched.count, 2)
        XCTAssertEqual(fetched[0].localIdentifier, "vid-loc")
        XCTAssertEqual(fetched[0].cloudIdentifier, "cloud-vid-1")
        XCTAssertTrue(fetched[0].isVideo)
        XCTAssertEqual(fetched[0].duration ?? 0, 27.4, accuracy: 0.01)
        XCTAssertFalse(fetched[0].isLivePhoto)

        XCTAssertEqual(fetched[1].localIdentifier, "live-loc")
        XCTAssertEqual(fetched[1].cloudIdentifier, "cloud-live-1")
        XCTAssertFalse(fetched[1].isVideo)
        XCTAssertTrue(fetched[1].isLivePhoto)
    }

    // MARK: - A-14: Recent +N Overflow Day Grid Data

    func testRecentDayGroupPreservesAllPhotosForOverflowGridSheet() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let dayStart = utc.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 9))!
        let photos = (0..<8).map { index in
            RecentLocalPhoto(
                id: "day-photo-\(index)",
                localAssetID: "day-photo-\(index)",
                date: dayStart.addingTimeInterval(Double(index) * 300)
            )
        }
        let groups = RecentStage2Feed.groupByDay(photos: photos, calendar: utc, now: dayStart.addingTimeInterval(7200))
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].collage.overflowCount, 5)
        XCTAssertEqual(groups[0].photos.count, 8, "Overflow day sheet must receive all 8 photos, not just the 3 collage tiles")
    }

    // MARK: - A-15: Root All-Tab Partner Arrival Toast Detection & Navigation

    func testPartnerActivityTrackerDetectsMemoriesAndRepliesAndRoutesOnEveryTab() {
        let base = Date(timeIntervalSince1970: 1_764_750_000)
        let initial = [
            RecentActivityInput(
                id: "mem-1",
                kind: .memory,
                isOwn: false,
                chapterID: "ch-1",
                chapterName: "Kyoto",
                photoID: "p-1",
                memoryID: "mem-1",
                text: "Initial memory",
                writtenAt: base,
                sortDate: base
            ),
        ]

        // Launch baseline never flashes a toast.
        XCTAssertNil(PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: nil, current: initial))
        let baseline = PhonePartnerActivityTracker.partnerActivityIDs(in: initial)
        XCTAssertEqual(baseline, ["mem-1"])

        // New partner reply arrives while user is on Chapters or Moments tab.
        let reply = RecentActivityInput(
            id: "reply-2",
            kind: .reply,
            isOwn: false,
            chapterID: "ch-1",
            chapterName: "Kyoto",
            photoID: "p-2",
            memoryID: "mem-own-2",
            text: "I remember that exact ramen shop!",
            writtenAt: base.addingTimeInterval(60),
            sortDate: base.addingTimeInterval(60)
        )
        let toast = PhonePartnerActivityTracker.detectNewPartnerActivity(
            previousIDs: baseline,
            current: initial + [reply]
        )
        XCTAssertEqual(toast?.arrival.count, 1)
        XCTAssertEqual(toast?.arrival.photoID, "p-2")
        XCTAssertEqual(toast?.arrival.memoryID, "mem-own-2")
        XCTAssertEqual(toast?.kind, .reply)
        XCTAssertEqual(toast?.activityIDs, ["reply-2"])

        // Navigation works across all three tabs (Recent, Chapters, Moments).
        let router = PhoneRouter()
        router.isShowingSettings = true
        for tab in PhoneTab.allCases {
            router.tab = tab
            if let toast {
                PhonePartnerActivityTracker.navigate(to: toast, on: router)
            }
            XCTAssertFalse(router.isShowingSettings)
            XCTAssertTrue(PhonePartnerActivityTracker.isViewingPhoto("p-2", on: router))
        }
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

// MARK: - Test Doubles

private final class P9MockAudioSessionBackend: PhoneAudioSessionBackend, @unchecked Sendable {
    struct CategoryCall {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    struct ActiveCall {
        let active: Bool
        let options: AVAudioSession.SetActiveOptions
    }

    var categoryCalls: [CategoryCall] = []
    var activeCalls: [ActiveCall] = []

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        categoryCalls.append(CategoryCall(category: category, mode: mode, options: options))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        activeCalls.append(ActiveCall(active: active, options: options))
    }
}

private final class P9MockPhotosAssetSource: PhotosAssetSource, @unchecked Sendable {
    var authorizationStatus: PhotosAuthorizationStatus = .authorized
    var candidates: [PhotosLibraryCandidate] = []
    var descriptorsByID: [String: PhotosAssetDescriptor] = [:]

    func requestAuthorization() async -> PhotosAuthorizationStatus { authorizationStatus }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids):
            return ids.compactMap { descriptorsByID[$0] }
        default:
            return Array(descriptorsByID.values)
        }
    }

    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] {
        candidates
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        P9NoOpObservation()
    }

    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] { [] }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? { nil }
    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { throw PhotosHistoryError.unavailable }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> { Set(candidates.map(\.localIdentifier)) }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }
}

private final class P9NoOpObservation: PhotosChangeObservation {
    func invalidate() {}
}
