import Foundation
import SwiftData
import XCTest
import MomentsCore
@testable import Moments

@MainActor
final class RecentlyDeletedTests: XCTestCase {
    private let day: TimeInterval = 86_400

    // MARK: Migration

    func testFrozenV7StoreOpensWithDeletionFieldsEmpty() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-v7-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeURL = folder.appending(path: "Moments.store")
        defer { try? FileManager.default.removeItem(at: folder) }

        let legacy = try MomentsPersistence.makeV7Container(url: storeURL)
        let oldContext = legacy.mainContext
        let item = SchemaV7.MediaItem(id: "frozen-v7-item", title: "Synthetic V7 item")
        oldContext.insert(item)
        oldContext.insert(SchemaV7.Memory(text: "Synthetic memory", mediaItem: item))
        oldContext.insert(SchemaV7.UserGroup(name: "Synthetic group"))
        oldContext.insert(SchemaV7.UserGroupItem(groupID: "group", mediaID: "frozen-v7-item"))
        oldContext.insert(SchemaV7.Person(id: "person-1", name: "Synthetic person"))
        oldContext.insert(SchemaV7.PhotoNote(mediaID: "frozen-v7-item", text: "Synthetic note"))
        try oldContext.save()

        let current = try MomentsPersistence.makeContainer(url: storeURL)
        let context = current.mainContext
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["frozen-v7-item"])
        XCTAssertNil(items.first?.deletedAt)
        XCTAssertNil(items.first?.ownerAccountID)
        XCTAssertNil(items.first?.importSourceIDsRaw)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.text), ["Synthetic memory"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroupItem>()).map(\.mediaID), ["frozen-v7-item"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).map(\.text), ["Synthetic note"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Person>()).map(\.name), ["Synthetic person"])
        // The Library's query still finds the old photo.
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil })).count, 1)

        context.insert(ImportSource(kind: .folder, name: "Synthetic folder", locationKey: "/synthetic"))
        RecentlyDeleted.moveToTrash(items, context: context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt != nil })).count, 1)
    }

    // MARK: Moving, recovering, purging

    func testOnlyOwnPhotosMoveAndComeBack() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let mine = MediaItem(id: "mine", title: "Mine")
        let partners = MediaItem(id: "partners", title: "Partner's")
        partners.ownerAccountID = "partner"
        context.insert(mine)
        context.insert(partners)
        try context.save()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(RecentlyDeleted.moveToTrash([mine, partners], now: now, context: context), ["mine"])
        XCTAssertEqual(mine.deletedAt, now)
        XCTAssertEqual(mine.deletedBy, MomentsAccount.localID)
        XCTAssertNil(partners.deletedAt)
        // Already there: nothing moves twice.
        XCTAssertEqual(RecentlyDeleted.moveToTrash([mine], context: context), [])
        // The partner deletes their own.
        XCTAssertEqual(RecentlyDeleted.moveToTrash([partners], accountID: "partner", context: context), ["partners"])

        XCTAssertEqual(RecentlyDeleted.daysLeft(mine, now: now), 30)
        XCTAssertEqual(RecentlyDeleted.daysLeft(mine, now: now.addingTimeInterval(29.5 * day)), 1)
        XCTAssertEqual(RecentlyDeleted.daysLeft(mine, now: now.addingTimeInterval(31 * day)), 0)

        XCTAssertEqual(RecentlyDeleted.recover([mine, partners], context: context), ["mine"])
        XCTAssertNil(mine.deletedAt)
        XCTAssertNil(mine.deletedBy)
        XCTAssertNotNil(partners.deletedAt)
    }

    func testPurgeRemovesExpiredPhotosAndWhatHangsOffThem() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = MediaItem(id: "old", title: "Old")
        let recent = MediaItem(id: "recent", title: "Recent")
        let kept = MediaItem(id: "kept", title: "Kept")
        for item in [old, recent, kept] { context.insert(item) }
        context.insert(Memory(text: "Synthetic memory", mediaItem: old))
        context.insert(PhotoNote(mediaID: "old", text: "Synthetic note"))
        context.insert(PhotoNote(mediaID: "kept", text: "Kept note"))
        let group = UserGroup(name: "Synthetic group")
        context.insert(group)
        context.insert(UserGroupItem(groupID: group.id, mediaID: "old"))
        context.insert(UserGroupItem(groupID: group.id, mediaID: "kept"))
        context.insert(FaceObservation(mediaID: "old", rect: (0, 0, 0.1, 0.1), embedding: Data(), cropData: Data(), quality: 1))
        context.insert(FaceScanRecord(id: "old"))
        old.setFavorite(true, context: context)
        let tag = Tag(id: "tag", displayName: "Synthetic tag")
        context.insert(tag)
        old.addTag(tag, context: context)
        try context.save()

        RecentlyDeleted.moveToTrash([old], now: now.addingTimeInterval(-31 * day), context: context)
        RecentlyDeleted.moveToTrash([recent], now: now.addingTimeInterval(-2 * day), context: context)

        XCTAssertEqual(RecentlyDeleted.purgeExpired(now: now, context: context, restoredAt: nil), 1)
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id)), ["recent", "kept"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).map(\.mediaID), ["kept"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroupItem>()).map(\.mediaID), ["kept"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<FaceObservation>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<FaceScanRecord>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Favorite>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaTag>()).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Tag>()).count, 1, "the tag itself stays")
        XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).count, 1, "the group stays")

        // Delete Now: only photos already in Recently Deleted.
        XCTAssertEqual(RecentlyDeleted.deletePermanently([recent, kept], context: context), 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["kept"])
    }

    private func checkTempStorage() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
        for folder in [VoiceAudioStore.defaultStoreFolderURL(), try XCTUnwrap(ThumbnailCache.diskCacheDirectory)] {
            guard TestDataIsolationGuard.isTestProcess, folder.resolvingSymlinksInPath().path.hasPrefix(temp) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    private func seedAudio(_ id: String, bucket: VoiceCachePolicy.StorageBucket = .own) throws -> URL {
        let url = VoiceAudioStore.rootFolder(in: VoiceAudioStore.defaultStoreFolderURL())
            .appendingPathComponent(bucket.folderName)
            .appendingPathComponent(VoiceCachePolicy.fileName(for: id))
        guard TestDataIsolationGuard.isTestProcess,
              url.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([7, 8, 9]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRolledBackPurgeDoesNotCleanOnUnrelatedSave() throws {
        try checkTempStorage()
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        context.autosaveEnabled = false
        let item = MediaItem(id: "rollback", title: "Synthetic")
        item.deletedAt = .now
        context.insert(item)
        try context.save()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let previews = SharedPreviewFiles(folder: folder)
        let url = try previews.write(Data([1]), mediaID: item.id)
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteUnknown) }
        defer { SaveProblems.guard.injectFailure = nil }
        XCTAssertEqual(RecentlyDeleted.deletePermanently([item], context: context, previewFiles: previews), 0)
        SaveProblems.guard.injectFailure = nil
        context.rollback()
        context.insert(MediaItem(id: "unrelated", title: "Other"))
        try context.save()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MediaItem>()), 2)
    }

    func testPurgeSaveFailureDoesNotCleanFilesOrPhotosTracking() throws {
        try checkTempStorage()
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-purge-save-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard folder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path) else {
            XCTFail("Synthetic store must be in the temporary directory"); return
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try MomentsPersistence.makeContainer(url: folder.appending(path: "Moments.store"))
        let context = container.mainContext
        let item = MediaItem(id: "failed-purge", source: .photos, title: "Synthetic")
        item.photosLocalIdentifier = "synthetic-photos-id"
        context.insert(item)
        let voice = VoiceMemory(id: "failed-purge-voice", mediaID: item.id, durationSeconds: 3, byteCount: 3, audioSHA256: String(repeating: "a", count: 64))
        context.insert(voice)
        try context.save()
        RecentlyDeleted.moveToTrash([item], now: Date(timeIntervalSince1970: 1_700_000_000), context: context)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "SharedPreviews", directoryHint: .isDirectory))
        let preview = try previews.write(Data([1, 2, 3]), mediaID: item.id)
        let ownAudio = try seedAudio(voice.id)
        context.autosaveEnabled = false
        let decisions = LibraryDecisions.shared
        let priorRemoved = decisions.object(forKey: PhotosRemovedInMoments.key)
        let priorDeleted = decisions.object(forKey: PhotosDeletedWithPhotos.key)
        defer {
            SaveProblems.guard.injectFailure = nil
            SaveProblems.shared.tryAgain()
            decisions.set(priorRemoved, forKey: PhotosRemovedInMoments.key)
            decisions.set(priorDeleted, forKey: PhotosDeletedWithPhotos.key)
        }
        let beforeRemoved = PhotosRemovedInMoments.identifiers()
        let beforeDeleted = PhotosDeletedWithPhotos.identifiers()
        SaveProblems.guard.injectFailure = { site in
            site.contains("RecentlyDeleted.swift") ? NSError(domain: "SyntheticSaveFailure", code: 1) : nil
        }
        XCTAssertEqual(RecentlyDeleted.deletePermanently([item], context: context, previewFiles: previews), 0)
        SaveProblems.guard.injectFailure = nil
        let fresh = ModelContext(container)
        XCTAssertNotNil(try fresh.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "failed-purge" })).first)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<VoiceMemory>()).map(\.id), ["failed-purge-voice"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertEqual(PhotosRemovedInMoments.identifiers(), beforeRemoved)
        XCTAssertEqual(PhotosDeletedWithPhotos.identifiers(), beforeDeleted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownAudio.path))
        SaveProblems.shared.tryAgain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownAudio.path), "retry commits cleanup once")
        XCTAssertTrue(PhotosRemovedInMoments.identifiers().contains("synthetic-photos-id"))
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-photos-id"))
        let afterRetry = ModelContext(container)
        XCTAssertTrue(try afterRetry.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)
        XCTAssertTrue(try afterRetry.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        try Data([1]).write(to: preview)
        try Data([2]).write(to: ownAudio)
        context.insert(MediaItem(id: "after-cleanup", title: "Other"))
        try context.save()
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownAudio.path))
    }

    func testThumbnailRemovalBeforeAndAfterIndexBootstrap() throws {
        // Exercise the cold fallback on a separate guarded directory before its
        // first scan, then recreate the file to exercise indexed removal.
        let coldDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-cold-thumbnail-\(UUID().uuidString)", isDirectory: true)
        guard coldDirectory.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/") else {
            XCTFail("Cold thumbnail fixture must be in the temporary directory"); return
        }
        try FileManager.default.createDirectory(at: coldDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: coldDirectory) }
        let coldID = "cold-\(UUID().uuidString)"
        let coldThumbnail = coldDirectory.appendingPathComponent("\(coldID)-24x24.jpg")
        try Data([9, 8, 7]).write(to: coldThumbnail)
        XCTAssertEqual(ThumbnailCache.removeFiles(in: coldDirectory, redo: [coldID], ifSavedBefore: [:]), [coldID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: coldThumbnail.path))

        try Data([6, 5, 4]).write(to: coldThumbnail)
        XCTAssertEqual(ThumbnailCache.removeFiles(in: coldDirectory, redo: [coldID], ifSavedBefore: [:]), [coldID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: coldThumbnail.path))
    }

    func testBackgroundSaveCompletesPurgeCleanupExactlyOnce() async throws {
        try checkTempStorage()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moments-bg-purge-\(UUID().uuidString)", isDirectory: true)
        guard folder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path) else {
            XCTFail("Synthetic store must be in the temporary directory"); return
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try MomentsPersistence.makeContainer(url: folder.appendingPathComponent("Moments.store"))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let item = MediaItem(id: "background-purge", source: .photos, title: "Synthetic")
        item.photosLocalIdentifier = "background-photos-id"
        let voice = VoiceMemory(id: "background-voice", mediaID: item.id, durationSeconds: 3, byteCount: 3, audioSHA256: String(repeating: "e", count: 64))
        context.insert(item)
        context.insert(voice)
        try context.save()
        RecentlyDeleted.moveToTrash([item], now: Date(timeIntervalSince1970: 1_700_000_000), context: context)
        let previews = SharedPreviewFiles(folder: folder.appendingPathComponent("SharedPreviews", isDirectory: true))
        let preview = try previews.write(Data([1, 2, 3]), mediaID: item.id)
        let audio = try seedAudio(voice.id)
        let thumbnailDirectory = try XCTUnwrap(ThumbnailCache.diskCacheDirectory)
        guard thumbnailDirectory.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/") else {
            XCTFail("Thumbnail fixture must be in a temporary folder"); return
        }
        let thumbnail = thumbnailDirectory.appendingPathComponent("\(item.id)-24x24.jpg")
        try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        try Data([6, 7, 8]).write(to: thumbnail)
        addTeardownBlock { try? FileManager.default.removeItem(at: thumbnail) }
        // Bootstrap the shared integration fixture's index without evicting it.
        XCTAssertEqual(ThumbnailCache.evictDiskCacheIfNeeded(in: thumbnailDirectory, maxBytes: Int64.max), 0)

        let decisions = LibraryDecisions.shared
        let priorRemoved = decisions.object(forKey: PhotosRemovedInMoments.key)
        let priorDeleted = decisions.object(forKey: PhotosDeletedWithPhotos.key)
        defer {
            SaveProblems.guard.injectFailure = nil
            SaveProblems.shared.tryAgain()
            decisions.set(priorRemoved, forKey: PhotosRemovedInMoments.key)
            decisions.set(priorDeleted, forKey: PhotosDeletedWithPhotos.key)
        }
        SaveProblems.guard.injectFailure = { site in
            site.contains("RecentlyDeleted.swift") ? NSError(domain: "SyntheticSaveFailure", code: 1) : nil
        }
        XCTAssertEqual(RecentlyDeleted.deletePermanently([item], context: context, previewFiles: previews), 0)
        SaveProblems.guard.injectFailure = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))

        try await Task.detached {
            let background = ModelContext(container)
            let persisted = try background.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "background-purge" })).first
            if let persisted { background.delete(persisted) }
            try background.save()
        }.value
        let cleanupObserved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: preview.path)
                && !FileManager.default.fileExists(atPath: audio.path)
                && !FileManager.default.fileExists(atPath: thumbnail.path)
                && PhotosRemovedInMoments.identifiers().contains("background-photos-id")
        }, object: nil)
        await fulfillment(of: [cleanupObserved], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumbnail.path))
        XCTAssertTrue(PhotosRemovedInMoments.identifiers().contains("background-photos-id"))
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("background-photos-id"))

        context.rollback()
        try Data([4]).write(to: preview)
        try Data([5]).write(to: audio)
        try Data([6]).write(to: thumbnail)
        context.insert(MediaItem(id: "background-unrelated-save", title: "Other"))
        try context.save()
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path), "cleanup must not run a second time")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "cleanup must not run a second time")
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnail.path), "cleanup must not run a second time")
    }

    func testPhotosDeletionProtectsTranscriptOnlyAndPendingVoiceMemories() throws {
        try checkTempStorage()
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let transcriptPhoto = MediaItem(id: "voice-transcript-photo", source: .photos, title: "Transcript")
        transcriptPhoto.photosLocalIdentifier = "photos-transcript"
        let pendingPhoto = MediaItem(id: "voice-pending-photo", source: .photos, title: "Pending")
        pendingPhoto.photosLocalIdentifier = "photos-pending"
        context.insert(transcriptPhoto)
        context.insert(pendingPhoto)
        context.insert(VoiceMemory(id: "voice-transcript", mediaID: transcriptPhoto.id, durationSeconds: 3, byteCount: 10, audioSHA256: String(repeating: "a", count: 64), transcript: "Only a voice memory"))
        context.insert(VoiceMemory(id: "voice-pending", mediaID: pendingPhoto.id, durationSeconds: 3, byteCount: 10, audioSHA256: String(repeating: "b", count: 64)))
        try context.save()
        let recording = try seedAudio("voice-pending")
        defer { PhotosDeletedWithPhotos.remove(["photos-transcript", "photos-pending"]) }

        XCTAssertEqual(try PhotosLibraryStore.followDeletions(localIdentifiers: ["photos-transcript", "photos-pending"], in: container), [])
        let fresh = ModelContext(container)
        let photos = try fresh.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(photos.count, 2)
        XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<VoiceMemory>()), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.path))
        XCTAssertTrue(photos.allSatisfy { $0.deletedAt == nil && $0.photosAssetMissing == true })
    }

    func testExpiredAndManualPurgeRemoveVoiceOnlyRecordsAndAudio() throws {
        try checkTempStorage()
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let old = MediaItem(id: "voice-expired-photo", source: .photos, title: "Expired")
        let manual = MediaItem(id: "voice-manual-photo", source: .photos, title: "Manual")
        context.insert(old)
        context.insert(manual)
        let oldVoice = VoiceMemory(id: "voice-expired-recording", mediaID: old.id, durationSeconds: 3, byteCount: 3, audioSHA256: String(repeating: "c", count: 64))
        let manualVoice = VoiceMemory(id: "voice-manual-recording", mediaID: manual.id, durationSeconds: 3, byteCount: 3, audioSHA256: String(repeating: "d", count: 64))
        context.insert(oldVoice)
        context.insert(manualVoice)
        try context.save()
        let oldAudio = try seedAudio(oldVoice.id)
        let manualAudio = try seedAudio(manualVoice.id, bucket: .cache)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        RecentlyDeleted.moveToTrash([old], now: now.addingTimeInterval(-31 * day), context: context)
        RecentlyDeleted.moveToTrash([manual], now: now.addingTimeInterval(-1 * day), context: context)
        XCTAssertEqual(RecentlyDeleted.purgeExpired(now: now, context: context, previewFiles: nil, restoredAt: nil), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: manualAudio.path))
        XCTAssertEqual(try context.fetch(FetchDescriptor<VoiceMemory>()).map(\.id), ["voice-manual-recording"])
        XCTAssertEqual(RecentlyDeleted.deletePermanently([manual], context: context, previewFiles: nil), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manualAudio.path))
        XCTAssertTrue(try context.fetch(FetchDescriptor<VoiceMemory>()).isEmpty)
    }

    // MARK: Undo and the viewer

    func testDeletingUndoesAndRedoes() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let item = MediaItem(id: "photo", title: "Photo")
        context.insert(item)
        try context.save()
        let selection = SelectionModel()
        selection.select("photo")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        PhotoDeletion.request(["photo"], confirm: false, selection: selection, context: context, undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertNotNil(item.deletedAt)
        XCTAssertTrue(selection.selectedItemIDs.isEmpty)
        XCTAssertEqual(selection.lastDeletion?.itemIDs, ["photo"])

        // ⌘Z still works after the bar has hidden itself.
        selection.lastDeletion = nil
        undoManager.undo()
        XCTAssertNil(item.deletedAt)
        selection.openViewer("photo", in: ["photo"])
        undoManager.redo()
        XCTAssertNotNil(item.deletedAt)
        XCTAssertNil(selection.viewerRequest, "Redo left the viewer on the deleted photo")
        undoManager.undo()
        XCTAssertNil(item.deletedAt)

        // A new delete; ⌘Z clears its bar.
        undoManager.beginUndoGrouping()
        PhotoDeletion.request(["photo"], confirm: false, selection: selection, context: context, undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertNotNil(selection.lastDeletion)
        undoManager.undo()
        XCTAssertNil(selection.lastDeletion, "The bar still offers Undo after ⌘Z")
        undoManager.removeAllActions()
        undoManager.beginUndoGrouping()
        PhotoDeletion.request(["photo"], confirm: false, selection: selection, context: context, undoManager: undoManager)
        undoManager.endUndoGrouping()

        // The bar's Undo leaves nothing for ⌘Z.
        let notice = try XCTUnwrap(selection.lastDeletion)
        PhotoDeletion.undo(notice, selection: selection, context: context, undoManager: undoManager)
        XCTAssertNil(item.deletedAt)
        XCTAssertFalse(undoManager.canUndo)
        XCTAssertNil(selection.lastDeletion)
    }

    func testDeleteAsksFirstAndLeavesPartnersPhotos() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let mine = MediaItem(id: "mine", title: "Mine")
        let partners = MediaItem(id: "partners", title: "Partner's")
        partners.ownerAccountID = "partner"
        context.insert(mine)
        context.insert(partners)
        try context.save()
        let selection = SelectionModel()
        let systemBeep = PhotoDeletion.beep
        defer { PhotoDeletion.beep = systemBeep }
        var beeps = 0
        PhotoDeletion.beep = { beeps += 1 }

        PhotoDeletion.request(["mine", "partners"], confirm: true, selection: selection, context: context, undoManager: nil)
        XCTAssertEqual(selection.pendingDeletion, PendingDeletion(itemIDs: ["mine"], othersCount: 1))
        XCTAssertNil(mine.deletedAt, "nothing moves before the alert is confirmed")
        XCTAssertEqual(beeps, 0)

        selection.pendingDeletion = nil
        PhotoDeletion.request(["partners"], confirm: true, selection: selection, context: context, undoManager: nil)
        XCTAssertNil(selection.pendingDeletion, "only a partner's photo: nothing to ask")
        XCTAssertEqual(beeps, 1, "it says once that there is nothing to delete")
        XCTAssertTrue(AppSound.isSilenced, "the test host itself makes no sound")
    }

    func testViewerMovesOnFromADeletedPhoto() {
        let selection = SelectionModel()
        selection.openViewer("b", in: ["a", "b", "c"])
        selection.forget(deleted: ["b"])
        XCTAssertEqual(selection.viewerRequest, ViewerRequest(itemIDs: ["a", "c"], itemID: "c"))
        selection.forget(deleted: ["c"])
        XCTAssertEqual(selection.viewerRequest, ViewerRequest(itemIDs: ["a"], itemID: "a"))
        selection.forget(deleted: ["a"])
        XCTAssertNil(selection.viewerRequest)
    }

    // MARK: Import sources

    func testRemovingAFolderKeepsPhotosAnotherFolderHolds() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let trip = ImportSource(kind: .folder, name: "Trip", locationKey: "/synthetic/trip")
        let other = ImportSource(kind: .folder, name: "Other", locationKey: "/synthetic/other")
        context.insert(trip)
        context.insert(other)
        let onlyTrip = MediaItem(id: "only-trip", source: .file, title: "A")
        onlyTrip.addImportSource(trip.id)
        let both = MediaItem(id: "both", source: .file, title: "B")
        both.addImportSource(trip.id)
        both.addImportSource(other.id)
        let elsewhere = MediaItem(id: "elsewhere", source: .file, title: "C")
        elsewhere.addImportSource(other.id)
        for item in [onlyTrip, both, elsewhere] { context.insert(item) }
        try context.save()

        let summaries = ImportSources.summaries(context: context)
        XCTAssertEqual(summaries.first { $0.id == trip.id }?.itemCount, 2)

        XCTAssertEqual(ImportSources.remove(trip, context: context), 1)
        XCTAssertNotNil(onlyTrip.deletedAt)
        XCTAssertNil(both.deletedAt)
        XCTAssertEqual(both.importSourceIDs, [other.id])
        XCTAssertNil(elsewhere.deletedAt)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).map(\.id), [other.id])
        // Settings runs the backfill again: the removed folder stays removed.
        ImportSources.backfill(context: context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).map(\.id), [other.id])
    }

    func testRemovingAFolderLeavesASourceWhoseIDOnlyContainsItsID() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let trip = ImportSource(kind: .folder, name: "Trip", locationKey: "/synthetic/trip")
        context.insert(trip)
        let inTrip = MediaItem(id: "in-trip", source: .file, title: "A")
        inTrip.addImportSource(trip.id)
        // Another source whose id starts with this one's, as the store's
        // text match would also find.
        let lookalike = MediaItem(id: "lookalike", source: .file, title: "B")
        lookalike.importSourceIDsRaw = trip.id + "-other"
        let alreadyDeleted = MediaItem(id: "already-deleted", source: .file, title: "C")
        alreadyDeleted.addImportSource(trip.id)
        alreadyDeleted.deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        for item in [inTrip, lookalike, alreadyDeleted] { context.insert(item) }
        try context.save()

        XCTAssertEqual(ImportSources.remove(trip, context: context), 1)
        XCTAssertNotNil(inTrip.deletedAt)
        XCTAssertNil(lookalike.deletedAt)
        XCTAssertEqual(lookalike.importSourceIDsRaw, trip.id + "-other")
        XCTAssertTrue(alreadyDeleted.importSourceIDs.isEmpty, "unlinked, so a recover doesn't tie it to a gone source")
    }

    func testRemovingApplePhotosMovesOnlyItsPhotos() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let photos = ImportSources.photosSource(context: context)
        let fromPhotos = MediaItem(id: "photos", source: .photos, title: "P")
        let fromFolder = MediaItem(id: "folder", source: .file, title: "F")
        let partners = MediaItem(id: "partner-photos", source: .photos, title: "Q")
        partners.ownerAccountID = "partner"
        for item in [fromPhotos, fromFolder, partners] { context.insert(item) }
        try context.save()

        XCTAssertEqual(ImportSources.remove(photos, context: context), 1)
        XCTAssertNotNil(fromPhotos.deletedAt)
        XCTAssertNil(fromFolder.deletedAt)
        XCTAssertNil(partners.deletedAt)
        // Only the partner's Apple Photos photos are left, so no source of mine comes back.
        ImportSources.backfill(context: context)
        let photosKind = ImportSource.Kind.photos.rawValue
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ImportSource>(predicate: #Predicate { $0.kindRaw == photosKind })), 0)
    }

    func testOutermostFoldersFoldSubfoldersIntoTheirParent() {
        let roots = ImportSources.outermostFolders(["/a/trip", "/a/trip/day1", "/a/trip/day2", "/a/tripping", "/b"])
        XCTAssertEqual(Set(roots), ["/a/trip", "/a/tripping", "/b"])
    }

    func testReimportingAFolderBringsBackItsDeletedPhotos() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("a.jpg"), date: Date(timeIntervalSince1970: 1_767_225_600), latitude: 0.01, longitude: 0.02, marker: 1)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("b.jpg"), date: Date(timeIntervalSince1970: 1_767_225_700), latitude: 0.01, longitude: 0.02, marker: 2)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let importer = FolderImporter(
            geocoder: FixedGeocoder(),
            geocodeCache: ImportGeocodeCache()
        )
        let first = try await importer.importFolder(folder, container: container)
        XCTAssertEqual(first.importedCount, 2)
        let context = container.mainContext
        defer { withExtendedLifetime(container) {} }
        let sources = try context.fetch(FetchDescriptor<ImportSource>())
        XCTAssertEqual(sources.count, 1)
        let source = try XCTUnwrap(sources.first)
        XCTAssertEqual(source.name, folder.lastPathComponent)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.importSourceIDs), [[source.id], [source.id]])

        XCTAssertEqual(ImportSources.remove(source, context: context), 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil })).count, 0)

        let again = try await importer.importFolder(folder, container: container)
        XCTAssertEqual(again.importedCount, 2)
        XCTAssertEqual(again.skippedCount, 0)
        let fresh = ModelContext(container)
        let items = try fresh.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 2, "no duplicates")
        XCTAssertTrue(items.allSatisfy { $0.deletedAt == nil })
        let newSource = try XCTUnwrap(try fresh.fetch(FetchDescriptor<ImportSource>()).first)
        XCTAssertTrue(items.allSatisfy { $0.importSourceIDs == [newSource.id] })
    }
}

private struct FixedGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City")
    }
}
