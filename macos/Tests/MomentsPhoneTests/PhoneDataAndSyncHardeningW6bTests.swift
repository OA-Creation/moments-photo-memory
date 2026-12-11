import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// W6b iPhone data-safety and sync hardening regression tests:
/// - SIM3-01 / SIM3-02: live `CKAccountChanged` while `.connected` updates
///   `PhoneAccount.lastSeenKey`, locks `SharingController`, freezes
///   `status.connection = .otherAccount`, and blocks `appBecameActive()` resurrection;
/// - SIM3-03: rescuing edited memory words when remote sync deletes the baseline
///   memory, and avoiding empty-string memory writes on conflict;
/// - SIM3-07: cleaning `writingSessions` in `leaveWriting` when the photo is
///   remotely soft-deleted;
/// - SIM2-04: cross-view `missingSyncedPreviewIDs` edition bump when another
///   view resolves the preview, plus single-shot refetch after corrupt preview eviction;
/// - SIM2-11: future-date demotion in `RecentStage2Feed.groupByDay`.
@MainActor
final class PhoneDataAndSyncHardeningW6bTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders.removeAll()
    }

    private func temporaryFolder(_ label: String = "W6bPhoneTests") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(url)
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let name = "moments.test.w6b.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeSyntheticJPEGData(width: Int = 120, height: Int = 120) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.65, green: 0.42, blue: 0.30, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    // MARK: - SIM3-01 / SIM3-02: Live CKAccountChanged while connected + appBecameActive lock

    func testConnectedPhoneSessionObservesLiveAccountChangeLocksSharingAndUpdatesLastSeenKey() async throws {
        let defaults = makeIsolatedDefaults()
        let library = PhoneLibrary(folder: temporaryFolder("sim3-01-phone-lib"))
        try library.prepare()
        try library.apply(.adopt("mark-A"))

        var currentCheck: PhoneAccount.Check = .signedIn("mark-A")
        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { currentCheck }
        )
        let connected = await waitUntil { session.status.connection == .connected && !session.isAsking }
        XCTAssertTrue(connected)
        XCTAssertEqual(defaults.string(forKey: PhoneAccount.lastSeenKey), "mark-A")
        let sharing = try XCTUnwrap(session.sharing)
        XCTAssertFalse(sharing.lockedForAccountSwitch)

        // Simulate Apple ID switching to account B while the session is already connected.
        currentCheck = .signedIn("mark-B")
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)

        let locked = await waitUntil {
            session.status.connection == .otherAccount && sharing.lockedForAccountSwitch
        }
        XCTAssertTrue(locked, "live CKAccountChanged while connected must lock sharing and freeze connection at .otherAccount")
        XCTAssertEqual(defaults.string(forKey: PhoneAccount.lastSeenKey), "mark-B", "lastSeenKey must update to the foreign account mark for next-launch moveAside")
        XCTAssertEqual(library.owner, "mark-A", "open library owner mark stays intact until next launch moves it aside")

        // Coming back to foreground must NOT resurrect engines or reconnect.
        await sharing.appBecameActive()
        XCTAssertTrue(sharing.lockedForAccountSwitch)
        XCTAssertFalse(sharing.testHasActiveEngines)
        XCTAssertEqual(session.status.connection, .otherAccount)

        // Even settling account A again on the locked launch stays frozen.
        session.settle(.signedIn("mark-A"))
        XCTAssertEqual(session.status.connection, .otherAccount)
    }

    func testSharingControllerTwoStepSignOutThenForeignAccountNotifiesPhoneSessionAndBlocksAppBecameActive() async throws {
        let defaults = makeIsolatedDefaults()
        let library = PhoneLibrary(folder: temporaryFolder("sim3-01-two-step"))
        try library.prepare()
        let markA = PhoneAccount.mark(of: "account-A")
        let markB = PhoneAccount.mark(of: "account-B")
        try library.apply(.adopt(markA))

        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .signedIn(markA) }
        )
        let connected = await waitUntil { session.status.connection == .connected && !session.isAsking }
        XCTAssertTrue(connected)

        let sharing = try XCTUnwrap(session.sharing)
        let syncRoot = temporaryFolder("sim3-01-sync-root")
        let accountAStore = try SyncStateStore(folder: SyncStateStore.accountFolder(root: syncRoot, accountID: "account-A"))
        sharing.testConfigureAccountSwitchState(
            container: session.container,
            accountID: "account-A",
            settingsStore: accountAStore,
            ownZoneKey: nil,
            expectedAccountMark: markA
        )

        // Step 1: Sign out -> accounts becomes nil, boundAccountID stays "account-A".
        await sharing.testApplyAccountAnswer(.signedOut, root: syncRoot)
        XCTAssertEqual(sharing.phase, .signedOut)
        XCTAssertEqual(sharing.testBoundAccountID, "account-A")

        // Step 2: Sign into account B -> foreign account callback fires into PhoneSession!
        await sharing.testApplyAccountAnswer(.signedIn("account-B"), root: syncRoot)
        XCTAssertTrue(sharing.lockedForAccountSwitch)
        XCTAssertEqual(session.status.connection, .otherAccount)
        XCTAssertEqual(defaults.string(forKey: PhoneAccount.lastSeenKey), markB)

        // Foreground appBecameActive must never resurrect engines.
        await sharing.appBecameActive()
        XCTAssertNil(sharing.testCurrentAccountID)
        XCTAssertFalse(sharing.testHasActiveEngines)
    }

    // MARK: - SIM3-03: Rescue edited memory when remote sync deletes baseline memory

    func testFinishWritingRescuesEditWhenRemoteSyncDeletesBaselineMemory() async throws {
        var recordedSaves: [Set<SyncRecordKey>] = []
        var recordedDeletes: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { saved, deleted in
                recordedSaves.append(saved)
                recordedDeletes.append(deleted)
            }
        )
        let photoID = "D0031"
        let original = try XCTUnwrap(try ownMemory(for: photoID, in: session))
        let originalID = original.id

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Rescued words written while remote deleted baseline.", for: photoID)

        // Simulate remote sync deleting the baseline memory before user taps Done.
        session.container.mainContext.delete(original)
        try session.container.mainContext.save()
        XCTAssertNil(try ownMemory(for: photoID, in: session))

        let finished = session.actions.finishWriting(for: photoID)
        XCTAssertTrue(finished)
        XCTAssertFalse(session.actions.isWriting(photoID: photoID))
        XCTAssertNil(session.actions.memoryDrafts[photoID], "RAM draft must clear once rescued to SwiftData")

        let rescued = try XCTUnwrap(try ownMemory(for: photoID, in: session), "rescued memory must persist in SwiftData")
        XCTAssertNotEqual(rescued.id, originalID)
        XCTAssertEqual(rescued.text, "Rescued words written while remote deleted baseline.")
        XCTAssertEqual(rescued.author, .me)
        XCTAssertEqual(rescued.authorAccountID, MomentsAccount.localID)
        XCTAssertEqual(session.actions.memoryText(for: photoID), "Rescued words written while remote deleted baseline.")
        XCTAssertTrue(
            recordedSaves.contains { $0.contains(SyncRecordKey(.memory, rescued.id)) },
            "rescued memory must be reported to onLocalSave so it uploads"
        )
    }

    func testFinishWritingWithEmptyDraftAfterRemoteMemoryDeleteClearsDraftWithoutInsertingBlankMemory() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, autosaveDelay: .seconds(60))
        let photoID = "D0031"
        let original = try XCTUnwrap(try ownMemory(for: photoID, in: session))

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("   \n ", for: photoID)
        session.container.mainContext.delete(original)
        try session.container.mainContext.save()

        XCTAssertTrue(session.actions.finishWriting(for: photoID))
        XCTAssertNil(session.actions.memoryDrafts[photoID])
        XCTAssertNil(try ownMemory(for: photoID, in: session), "blank draft after remote delete must not insert an empty memory")
    }

    func testConflictWithEmptyDraftDeletesMemoryInsteadOfWritingEmptyString() async throws {
        var recordedDeletes: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            autosaveDelay: .seconds(60),
            onLocalSave: { _, deleted in recordedDeletes.append(deleted) }
        )
        let photoID = "D0031"
        let original = try XCTUnwrap(try ownMemory(for: photoID, in: session))
        let originalID = original.id

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("   ", for: photoID)

        // Simulate remote edit bumping revision while user cleared the draft.
        original.text = "Remote concurrent edit"
        original.revision += 1
        original.updatedAt = .now.addingTimeInterval(5)
        try session.container.mainContext.save()

        XCTAssertTrue(session.actions.finishWriting(for: photoID))
        XCTAssertNil(try ownMemory(for: photoID, in: session), "clearing draft on conflict must delete instead of writing empty text")
        XCTAssertTrue(recordedDeletes.contains { $0.contains(SyncRecordKey(.memory, originalID)) })
    }

    // MARK: - SIM3-07: leaveWriting cleans writingSessions on remotely soft-deleted photo

    func testLeaveWritingCleansWritingSessionWhenPhotoWasRemotelySoftDeleted() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, autosaveDelay: .seconds(60))
        let photoID = "D0031"

        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft("Draft before remote photo soft-delete", for: photoID)
        XCTAssertTrue(session.actions.isWriting(photoID: photoID))

        // Remotely soft-delete the photo.
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        let item = try XCTUnwrap(try session.container.mainContext.fetch(descriptor).first)
        item.deletedAt = .now
        try session.container.mainContext.save()

        let saved = session.actions.leaveWriting(for: photoID)
        XCTAssertFalse(saved)
        XCTAssertFalse(session.actions.isWriting(photoID: photoID), "writingSessions entry must not leak after leaving a soft-deleted photo")
        XCTAssertEqual(session.actions.memoryDrafts[photoID], "Draft before remote photo soft-delete")
    }

    // MARK: - SIM2-04: Cross-view edition bump & corrupt preview eviction refetch

    func testPhoneThumbnailsBumpsEditionForCrossViewRefreshWhenMissingPreviewResolves() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("sim2-04-previews"))
        let cacheFolder = temporaryFolder("sim2-04-cache")
        let jpegData = try makeSyntheticJPEGData(width: 400, height: 300)

        let ownPhoto = MediaItem(id: "own-cross-view-1", source: .file)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        context.insert(ownPhoto)
        try context.save()

        actor Gate {
            var ready = false
            func setReady(_ value: Bool) { ready = value }
            func isReady() -> Bool { ready }
        }
        let gate = Gate()
        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: ThumbnailCache(directory: cacheFolder, photos: nil),
            fetchOwnPreview: { mediaID in
                guard await gate.isReady() else { return nil }
                return try? previewFiles.write(jpegData, mediaID: mediaID)
            }
        )

        // 1. Chapters tile requests at 270x210 before transport is ready -> misses and records ID.
        let chaptersInitial = await thumbnails.image(for: "own-cross-view-1", width: 270, height: 210)
        XCTAssertNil(chaptersInitial)
        XCTAssertEqual(thumbnails.edition(of: "own-cross-view-1"), 0)

        // 2. Transport becomes ready; WritingPage requests same photo at 1170x2532.
        await gate.setReady(true)
        let writingLoaded = await thumbnails.image(for: "own-cross-view-1", width: 1170, height: 2532)
        XCTAssertNotNil(writingLoaded)
        XCTAssertGreaterThan(
            thumbnails.edition(of: "own-cross-view-1"),
            0,
            "resolving a previously missing synced preview must bump edition so mounted views at other dimensions refresh immediately"
        )
    }

    func testPhoneThumbnailsRefetchesOnceWhenCorruptPreviewEvictedAtDecodeTime() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("sim2-04-corrupt-previews"))
        let cacheFolder = temporaryFolder("sim2-04-corrupt-cache")
        let validJPEG = try makeSyntheticJPEGData(width: 300, height: 200)

        let ownPhoto = MediaItem(id: "own-corrupt-1", source: .file)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        context.insert(ownPhoto)
        try context.save()

        actor Counter {
            var calls = 0
            func bump() -> Int { calls += 1; return calls }
            func count() -> Int { calls }
        }
        let counter = Counter()

        // First call returns corrupt file (ThumbnailCache evicts it); retry returns valid JPEG.
        let thumbnails = PhoneThumbnails(
            store: LibraryStore(),
            context: context,
            cache: ThumbnailCache(directory: cacheFolder, photos: nil),
            fetchOwnPreview: { mediaID in
                let call = await counter.bump()
                if call == 1 {
                    return try? previewFiles.write(Data("CORRUPT-BYTES".utf8), mediaID: mediaID)
                }
                return try? previewFiles.write(validJPEG, mediaID: mediaID)
            }
        )

        // First request gets corrupt file, fails decode, records in missingSyncedPreviewIDs (no infinite loop!).
        let firstAttempt = await thumbnails.image(for: "own-corrupt-1", width: 240, height: 240)
        XCTAssertNil(firstAttempt)
        let callsAfterFirst = await counter.count()
        XCTAssertEqual(callsAfterFirst, 1, "must never loop infinitely when fetched preview is unreadable")

        // When online/sync retries, edition bumps and the valid preview decodes cleanly.
        let edBeforeRetry = thumbnails.edition(of: "own-corrupt-1")
        thumbnails.retryMissingSyncedPreviews()
        XCTAssertEqual(thumbnails.edition(of: "own-corrupt-1"), edBeforeRetry + 1)

        let secondAttempt = await thumbnails.image(for: "own-corrupt-1", width: 240, height: 240)
        XCTAssertNotNil(secondAttempt)
    }

    // MARK: - SIM2-11: Future-date demotion on iOS RecentStage2Feed

    func testRecentStage2FeedDemotes2038FuturePhotoBelowTodayAndYesterday() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 12))!
        let today = utc.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 9))!
        let yesterday = utc.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 18))!
        let year2038 = utc.date(from: DateComponents(year: 2038, month: 1, day: 18, hour: 12))!

        let groups = RecentStage2Feed.groupByDay(
            photos: [
                RecentLocalPhoto(id: "p-2038", date: year2038),
                RecentLocalPhoto(id: "p-yesterday", date: yesterday),
                RecentLocalPhoto(id: "p-today", date: today),
            ],
            calendar: utc,
            now: now
        )
        XCTAssertEqual(groups.map(\.dayKey), ["2026-12-11", "2026-12-10", "2038-01-18"])
    }

    // MARK: - Helpers

    private func ownMemory(for photoID: String, in session: PhoneSession) throws -> Memory? {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        return try session.container.mainContext.fetch(descriptor).first?.ownMemory
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
