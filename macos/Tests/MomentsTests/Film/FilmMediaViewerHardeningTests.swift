import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import MomentsCore
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Unit tests covering W4 hardening across Chapter Film state machine,
/// cache hygiene & backup exclusion, media metadata/previews, and Mac Viewer.
@MainActor
final class FilmMediaViewerHardeningTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("W4HardeningTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - F-06: FilmScriptSheet subtitle trailing spaces

    func testSubtitleDraftsPreserveTrailingSpacesWhileTypingAndTrimOnCommit() throws {
        var script = try FilmScript(data: Data(FilmStandInSamples.script.utf8))
        var drafts = FilmScriptSubtitleDrafts()
        let key = FilmScriptSubtitleDrafts.Key(shotID: "s02", index: 0)

        // Typing multi-word English subtitles must preserve trailing spaces mid-keystroke.
        drafts.setDraft("Hello ", for: key)
        XCTAssertEqual(drafts.text(for: key, fallback: "fallback"), "Hello ")
        drafts.setDraft("Hello world ", for: key)
        XCTAssertEqual(drafts.text(for: key, fallback: "fallback"), "Hello world ")

        // Commit trims surrounding whitespace and clears the quote marker.
        let changed = drafts.commit(key, into: &script)
        XCTAssertTrue(changed)
        XCTAssertEqual(script.shots[1].subtitles[0].text, "Hello world")
        XCTAssertNil(script.shots[1].subtitles[0].quote)
    }

    // MARK: - S-06, F-01, F-02, F-05: Polling guard, relaunch resume, disconnect & partner character asks

    private struct StubSigner: FilmRelaySigner {
        let deviceID: String
        func signature(for message: Data) throws -> Data { Data() }
    }

    func testIdlePollingGuardAndExponentialBackoff() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        let folder = FilmFolder(root: tempRoot.appending(path: "FilmIdle", directoryHint: .isDirectory))
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(60))

        // Unlinked: never starts background partner polling.
        director.watchPartner()
        XCTAssertFalse(director.shouldPollPartnerInBackground)
        XCTAssertFalse(director.isWatchingPartner)

        // Partner (non-owner): checks on foreground activation, never runs idle background loop.
        try await studio.join(relay.invite(owner: false))
        director.watchPartner()
        XCTAssertFalse(director.shouldPollPartnerInBackground)
        XCTAssertFalse(director.isWatchingPartner)

        // Owner: exponential backoff scales 60s -> 120s -> 240s -> 480s -> 900s cap.
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 0), .seconds(60))
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 1), .seconds(120))
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 2), .seconds(240))
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 3), .seconds(480))
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 4), .seconds(900))
        XCTAssertEqual(FilmDirector.nextIdlePollInterval(consecutiveIdleChecks: 8), .seconds(900))
    }

    func testRelaunchFollowResumesActiveJobsAndDisconnectStopsPolling() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))

        let folder = FilmFolder(root: tempRoot.appending(path: "FilmRelaunch", directoryHint: .isDirectory))
        try folder.save(FilmChapterRecord(chapterID: "c-live", title: "Live", style: "water", jobID: "j-live", jobKind: .draw))

        // Simulate relaunch: new director loads the persisted in-progress record and resumes polling on follow().
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(10))
        XCTAssertFalse(director.isFollowingJobs)
        director.follow()
        XCTAssertTrue(director.isFollowingJobs)

        // Disconnecting stops polling and clears active job state cleanly.
        studio.disconnect()
        XCTAssertFalse(director.isFollowingJobs)
        XCTAssertFalse(director.isWatchingPartner)
        XCTAssertNil(director.records["c-live"]?.jobID)
        XCTAssertTrue(director.asks.isEmpty)
    }

    func testPartnerCharacterJobWithoutAutoConfirmIsSurfacedAndConfirmable() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        let partnerDevice = relay.addDevice(name: "Partner Mac", owner: false)
        let partner = FilmRelayClient(base: relay.address, signer: StubSigner(deviceID: partnerDevice.id), transport: relay.transport)
        let folder = FilmFolder(root: tempRoot.appending(path: "FilmCharAsk", directoryHint: .isDirectory))
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))

        // Partner creates a .character job (chapter == nil) without autoConfirm.
        let job = try await partner.createJob(.init(kind: .character, title: "Rain", chapter: nil))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))

        await director.lookForPartnersFilms()
        XCTAssertEqual(director.asks[FilmDirector.charactersID]?.id, job.id)

        await director.confirm(job: job.id)
        XCTAssertNil(director.asks[FilmDirector.charactersID])
        XCTAssertEqual(relay.status(of: job.id), .running)
    }

    // MARK: - F-09 & S-12: FilmPackager guards, capping & partner favorites

    func testFilmPackagerRejectsEmptyChaptersCapsOversizedChaptersAndIncludesPartnerFavorites() async throws {
        // 1. 0-photo package without prebuilt script throws .noReadablePhotos.
        let emptyInput = FilmPackage.Input(
            title: "Empty", kind: "trip", startDate: nil, endDate: nil,
            people: [], days: [], route: [], photos: [], memories: []
        )
        do {
            _ = try await FilmPackager.pack(.init(input: emptyInput, sources: [:]))
            XCTFail("Expected 0-photo pack to throw FilmPackagerError.noReadablePhotos")
        } catch let error as FilmPackagerError {
            XCTAssertEqual(error, .noReadablePhotos)
        }

        // 2. Oversized 500-photo chapter is capped cleanly to maxPackagePhotos while keeping memories/favorites.
        let manyPhotos: [FilmPackage.Photo] = (0..<500).map { idx in
            FilmPackage.Photo(
                sourceID: "p-\(idx)",
                day: (idx / 50) + 1,
                takenAt: Date(timeIntervalSince1970: Double(idx * 60)),
                place: nil,
                favorite: idx == 499,
                people: [],
                memoryCount: idx == 498 ? 1 : 0,
                commentCount: 0
            )
        }
        let capped = FilmPackager.capPhotos(manyPhotos)
        XCTAssertEqual(capped.count, FilmPackager.maxPackagePhotos)
        XCTAssertTrue(capped.contains { $0.sourceID == "p-499" }, "favorite must be kept")
        XCTAssertTrue(capped.contains { $0.sourceID == "p-498" }, "photo with memory must be kept")
        XCTAssertEqual(Set(capped.map(\.day)).count, 10, "every day keeps representation")

        // 3. Partner favorites count alongside own favorites.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let noon = Date(timeIntervalSince1970: 1_772_452_800)
        let item = MediaItem(id: "partner-fav-photo", captureDate: noon, width: 1200, height: 800, localDayKey: "2026-03-02")
        context.insert(item)
        item.setFavorite(true, accountID: "partner-account", context: context)
        try context.save()

        let snap = TimelineItemSnapshot(id: item.id, date: noon, tripID: "trip-fav", dayKey: "2026-03-02")
        let source = TimelineSourceTrip(id: "trip-fav", name: "Fav Trip", itemIDs: [item.id])
        let doc = TimelineBuilder(calendar: .current).build(items: [snap], trips: [source])
        let chapter = try XCTUnwrap(doc.trips.first { $0.id == "trip-fav" })

        let prepared = try FilmPackager.prepare(
            chapter, title: "Fav Trip", kind: "trip", isRelayOwner: true, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )
        XCTAssertEqual(prepared.input.photos.first?.favorite, true, "partner favorite must rank as favorite")
    }

    // MARK: - F-10: FilmVideoSaver temp cleanup & atomic copy

    func testFilmVideoSaverAtomicCopyAndTempCleanup() throws {
        let source = tempRoot.appending(path: "film.mp4")
        try Data("new-film-bytes".utf8).write(to: source)
        let target = tempRoot.appending(path: "destination.mp4")
        try Data("old-film-bytes".utf8).write(to: target)

        try FilmVideoSaver.copyAtomically(from: source, to: target)
        XCTAssertEqual(try Data(contentsOf: target), Data("new-film-bytes".utf8))

        // Failed copy leaves existing target intact.
        let missing = tempRoot.appending(path: "missing.mp4")
        XCTAssertThrowsError(try FilmVideoSaver.copyAtomically(from: missing, to: target))
        XCTAssertEqual(try Data(contentsOf: target), Data("new-film-bytes".utf8))

        // Named copy cleans up its temporary folder.
        let copy = try XCTUnwrap(FilmVideoSaver.namedCopy(of: source, title: "Trip: Rain/Day"))
        let copyFolder = copy.deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        FilmVideoSaver.cleanUpTemporaryCopy(copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copyFolder.path))
    }

    // MARK: - S-05: Backup exclusions, ThumbnailCache LRU & RecentlyDeleted orphan cleanup

    func testBackupExclusionsThumbnailLRUAndPermanentDeleteCleanup() throws {
        // 1. SharedPreviewFiles marks folder and file excluded from backup.
        let previewsDir = tempRoot.appending(path: "SharedPreviews", directoryHint: .isDirectory)
        let previewFiles = SharedPreviewFiles(folder: previewsDir)
        let writtenPreview = try previewFiles.write(Data(repeating: 0xAB, count: 64), mediaID: "m-purge")
        XCTAssertEqual(try previewsDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try writtenPreview.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // 2. PhotoReplica marks .replica snapshot excluded from backup.
        let replicaFile = tempRoot.appending(path: "Moments.store.replica")
        try Data("replica".utf8).write(to: replicaFile)
        PhotoReplica.excludeSnapshotFromBackup(at: replicaFile)
        XCTAssertEqual(try replicaFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // 3. ThumbnailCache marks directory excluded from backup and evicts oldest-accessed files past budget.
        let thumbDir = tempRoot.appending(path: "Thumbnails", directoryHint: .isDirectory)
        _ = ThumbnailCache(directory: thumbDir, photos: nil)
        XCTAssertEqual(try thumbDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let oldFile = thumbDir.appending(path: "old-100x100.jpg")
        let midFile = thumbDir.appending(path: "mid-100x100.jpg")
        let newFile = thumbDir.appending(path: "new-100x100.jpg")
        let payload = Data(repeating: 0xFF, count: 1_000)
        try payload.write(to: oldFile)
        try payload.write(to: midFile)
        try payload.write(to: newFile)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: oldFile.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: midFile.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: newFile.path)
        var oldVals = URLResourceValues(); oldVals.contentAccessDate = now.addingTimeInterval(-300)
        var midVals = URLResourceValues(); midVals.contentAccessDate = now.addingTimeInterval(-200)
        var newVals = URLResourceValues(); newVals.contentAccessDate = now.addingTimeInterval(-10)
        var oldMut = oldFile; var midMut = midFile; var newMut = newFile
        try? oldMut.setResourceValues(oldVals)
        try? midMut.setResourceValues(midVals)
        try? newMut.setResourceValues(newVals)

        let evicted = ThumbnailCache.evictDiskCacheIfNeeded(in: thumbDir, maxBytes: 2_100)
        XCTAssertEqual(evicted, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: midFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))

        // 4. RecentlyDeleted.deletePermanently purges orphaned Comment rows AND SharedPreviews files.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "m-purge", title: "To Purge")
        context.insert(item)
        let memory = Memory(id: "mem-purge", text: "Memory", mediaItem: item)
        context.insert(memory)
        let comment = Comment(memoryID: "mem-purge", text: "Orphan candidate", authorAccountID: "partner")
        context.insert(comment)
        let keptItem = MediaItem(id: "m-keep", title: "Keep")
        context.insert(keptItem)
        let keptMem = Memory(id: "mem-keep", text: "Keep", mediaItem: keptItem)
        context.insert(keptMem)
        let keptComment = Comment(memoryID: "mem-keep", text: "Stays", authorAccountID: "partner")
        context.insert(keptComment)
        try context.save()

        RecentlyDeleted.moveToTrash([item], context: context)
        let purged = RecentlyDeleted.deletePermanently([item], context: context, previewFiles: previewFiles)
        XCTAssertEqual(purged, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: writtenPreview.path), "SharedPreview must be deleted on permanent purge")
        let remainingComments = try context.fetch(FetchDescriptor<Comment>())
        XCTAssertEqual(remainingComments.map(\.memoryID), ["mem-keep"], "orphan comment must be deleted")
    }

    // MARK: - V3-PartA, S-14, B1: Folder video preview, EXIF rotation, corrupt image & originalFilename

    func testSharedPreviewProducerGeneratesPosterFrameForFolderVideo() async throws {
        let videoURL = tempRoot.appending(path: "clip.mov")
        try await writeSolidVideo(width: 480, height: 360, to: videoURL)
        let bookmark = Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(videoURL.path.utf8)
        let previewsDir = tempRoot.appending(path: "VideoPreviews", directoryHint: .isDirectory)
        let files = SharedPreviewFiles(folder: previewsDir)

        let produced = await SharedPreviewProducer.produce([
            SharedPreviewProducer.Source(
                mediaID: "folder-video-1",
                photosLocalIdentifier: nil,
                bookmark: bookmark,
                pixelWidth: 480,
                pixelHeight: 360
            )
        ], into: files)

        XCTAssertEqual(produced, 1)
        let jpeg = try XCTUnwrap(files.data(mediaID: "folder-video-1"))
        let decoded = try XCTUnwrap(ImageDecoding.image(from: jpeg))
        XCTAssertGreaterThanOrEqual(max(decoded.width, decoded.height), SharedPreviewProducer.minimumUsableLongEdge)
    }

    func testMediaMetadataReaderSwapsEXIFRotatedDimensionsAndRejectsCorruptFiles() async throws {
        let reader = MediaMetadataReader()

        // EXIF Orientation 6 (90 deg CW): raw 400x200 must report width=200, height=400.
        let rotatedURL = tempRoot.appending(path: "portrait-exif6.jpg")
        try writeJPEG(width: 400, height: 200, orientation: 6, to: rotatedURL)
        let meta = try await reader.read(url: rotatedURL)
        XCTAssertEqual(meta.width, 200)
        XCTAssertEqual(meta.height, 400)

        // Truncated <1KB JPEG (missing EOI) must be rejected as unreadable.
        let validBytes = try Data(contentsOf: rotatedURL)
        let truncatedURL = tempRoot.appending(path: "truncated.jpg")
        try validBytes.prefix(min(300, validBytes.count / 2)).write(to: truncatedURL)
        do {
            _ = try await reader.read(url: truncatedURL)
            XCTFail("Truncated JPEG must fail to import")
        } catch MediaMetadataReaderError.unreadable {
            // Expected
        }

        // Corrupt <1KB garbage file named .jpg must be rejected as unreadable.
        let garbageURL = tempRoot.appending(path: "garbage.jpg")
        try Data("not a real jpeg".utf8).write(to: garbageURL)
        do {
            _ = try await reader.read(url: garbageURL)
            XCTFail("Corrupt JPEG must fail to import")
        } catch MediaMetadataReaderError.unreadable {
            // Expected
        }
    }

    func testPhotosMetadataMapperPreservesOriginalFilenameWithFallback() {
        let mapper = PhotosMetadataMapper()
        let named = PhotosAssetDescriptor(
            localIdentifier: "A/L0/001",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: .image,
            pixelWidth: 4032,
            pixelHeight: 3024,
            originalFilename: "IMG_4821.HEIC"
        )
        XCTAssertEqual(mapper.map(named).metadata.fileName, "IMG_4821.HEIC")

        let unnamed = PhotosAssetDescriptor(
            localIdentifier: "B/L0/002",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: .image,
            pixelWidth: 4032,
            pixelHeight: 3024
        )
        XCTAssertEqual(mapper.map(unnamed).metadata.fileName, "Apple Photos asset")
    }

    // MARK: - B1 & V3-PartA: Viewer timezone parity, Spacebar, Postcard & Partner notification click

    func testPhotoViewerTimezoneParityAndVideoSpacebarAction() throws {
        // 2026-07-10 22:30 UTC is July 11 07:30 in Tokyo (+09:00), July 10 15:30 in Los Angeles (-07:00).
        let instant = Date(timeIntervalSince1970: 1_783_722_600)
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let la = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))

        let tokyoTitle = PhotoViewer.formattedTitle(date: instant, timeZone: tokyo, fallbackTitle: "Fallback")
        let laTitle = PhotoViewer.formattedTitle(date: instant, timeZone: la, fallbackTitle: "Fallback")
        XCTAssertNotEqual(tokyoTitle, laTitle)
        XCTAssertTrue(tokyoTitle.contains(PhotoDateEditor.dayText(instant, in: tokyo)))
        XCTAssertTrue(tokyoTitle.contains(PhotoDateEditor.timeText(instant, in: tokyo)))

        // Video Space toggles playback when player exists, ignores while loading; still photo closes.
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: true, player: AVPlayer()), .togglePlayback)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: true, player: nil), .ignore)
        XCTAssertEqual(PhotoViewer.spaceAction(isVideo: false, player: nil), .close)

        // Postcard compact room fits strictly inside a 652 pt window.
        let compactRoom = PostcardSheet.roomForContent(windowHeight: 652)
        XCTAssertLessThanOrEqual(compactRoom, 470)
        XCTAssertLessThanOrEqual(PostcardSheet.previewBoxHeight(orientation: .portrait, contentRoom: compactRoom), 240)
        XCTAssertLessThanOrEqual(PostcardSheet.messageEditorHeight(contentRoom: compactRoom), 96)
    }

    func testPartnerNotificationClickRoutesToPhotoViewer() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "notif-photo", title: "Sunset")
        context.insert(item)
        let memory = Memory(id: "notif-memory", text: "Partner wrote here", mediaItem: item)
        context.insert(memory)
        try context.save()

        let userInfo: [AnyHashable: Any] = [PageLink.notificationMemoryKey: "notif-memory"]
        let routed = MacNotificationRouter.shared.handleNotificationUserInfo(userInfo)
        XCTAssertTrue(routed)
        let link = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        XCTAssertEqual(link, .memory("notif-memory"))

        let selection = SelectionModel()
        MomentsApp.openPageLink(link, selection: selection, container: container)
        XCTAssertEqual(selection.viewerRequest?.itemID, "notif-photo")
    }

    // MARK: - Helpers

    private func writeJPEG(width: Int, height: Int, orientation: Int, to url: URL) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func writeSolidVideo(width: Int, height: Int, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<20 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self) {
                let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = y * rowBytes + x * 4
                        base[offset] = 40; base[offset + 1] = 190; base[offset + 2] = 60; base[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
