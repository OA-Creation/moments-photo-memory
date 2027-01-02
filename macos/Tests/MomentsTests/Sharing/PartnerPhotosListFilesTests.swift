import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The two lists of photos from the partner that are in Apple Photos already:
/// what they write to disk, and that they survive a restart and a full disk.
final class PartnerPhotosListFilesTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "PartnerPhotosListFilesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var guardURL: URL { folder.appending(path: "guard.json") }
    private var bindingsURL: URL { folder.appending(path: "bindings.json") }
    private func changes(_ name: String) -> URL { folder.appending(path: "\(name).changes.jsonl") }

    private func binding(_ mediaID: String, cloud: String) -> PartnerAssetBinding {
        PartnerAssetBinding(
            mediaID: mediaID, cloudIdentifier: cloud, origin: .savedByMoments, mediaKindRaw: "photo", updatedAt: t0
        )
    }

    func testSavingManyPhotosWritesAFewTimesTheLists() async throws {
        let store = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        let writeGuard = PartnerPhotosWriteGuard(storageURL: guardURL)
        let library = ListFilesLibraryClient()
        let summary = await saver(library, store, writeGuard).processItems(items(2_000), forceImmediate: true)
        XCTAssertEqual(summary.savedNew, 2_000)

        let written = store.bytesWritten + writeGuard.bytesWritten
        print("2,000 photos: \(written) bytes written")
        // Writing both whole lists for each photo took over 200 MB here.
        XCTAssertLessThan(written, 3_000_000)

        let again = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        let guardAgain = PartnerPhotosWriteGuard(storageURL: guardURL)
        for item in items(2_000) {
            let localID = try XCTUnwrap(again.localIdentifier(for: item.mediaID))
            XCTAssertTrue(guardAgain.contains(localID))
        }
        XCTAssertEqual(again.pendingCloudIDPromotions().count, 2_000)
    }

    func testListsOfTheLastVersionAreRead() throws {
        try Data(#"["local-1","local-2"]"#.utf8).write(to: guardURL)
        try Data("""
        {"localIDByMediaID":{"m1":"local-1","m2":"local-2"},"pendingCloudIDPromotion":{"m2":"local-2"},\
        "awaitingICloudPhotosSince":{"m3":721692800},"albumLocalIdentifier":"album-1"}
        """.utf8).write(to: bindingsURL)

        let writeGuard = PartnerPhotosWriteGuard(storageURL: guardURL)
        writeGuard.register("local-3")
        let store = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        XCTAssertEqual(store.albumLocalIdentifier(), "album-1")
        XCTAssertEqual(store.pendingCloudIDPromotions(), ["m2": "local-2"])
        XCTAssertEqual(store.awaitingICloudMediaIDs(now: Date(timeIntervalSinceReferenceDate: 721_692_801)), ["m3"])
        store.setLocalIdentifier("local-3", forMediaID: "m3")
        store.clearPendingCloudIDPromotion(mediaID: "m2")
        store.evictInMemory(mediaIDs: ["m1"])
        store.setAlbumLocalIdentifier("album-2")

        let restarted = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        XCTAssertNil(restarted.localIdentifier(for: "m1"))
        XCTAssertEqual(restarted.localIdentifier(for: "m2"), "local-2")
        XCTAssertEqual(restarted.mediaID(forLocalIdentifier: "local-3"), "m3")
        XCTAssertEqual(restarted.pendingCloudIDPromotions(), [:])
        XCTAssertEqual(restarted.awaitingICloudMediaIDs(now: t0), [])
        XCTAssertEqual(restarted.albumLocalIdentifier(), "album-2")
        let guardAgain = PartnerPhotosWriteGuard(storageURL: guardURL)
        XCTAssertTrue(["local-1", "local-2", "local-3"].allSatisfy { guardAgain.contains($0) })
    }

    func testAPhotoIsKnownAsSavedBeforePhotosIsAskedForItsCloudID() async throws {
        let library = ListFilesLibraryClient()
        let bindings = bindingsURL
        library.whenAskedForCloudIDs = { localIDs in
            // What a restart would find if the app stopped right here.
            let restarted = PartnerAssetBindingStore(localCacheURL: bindings)
            return localIDs.allSatisfy { restarted.mediaID(forLocalIdentifier: $0) != nil }
        }
        _ = await saver(
            library, PartnerAssetBindingStore(localCacheURL: bindingsURL), PartnerPhotosWriteGuard(storageURL: guardURL)
        ).processItems(items(3))
        XCTAssertEqual(library.answersWhenAsked, [true])
    }

    /// A folder in the file's place refuses every write, as a full disk does.
    private func refuseWrites(_ name: String, _ refuse: Bool) throws {
        if refuse {
            try? FileManager.default.removeItem(at: changes(name))
            try FileManager.default.createDirectory(at: changes(name), withIntermediateDirectories: false)
        } else {
            try FileManager.default.removeItem(at: changes(name))
        }
    }

    func testAFullDiskLetsNothingIntoApplePhotos() async throws {
        let library = ListFilesLibraryClient()
        for name in ["guard", "bindings"] {
            for count in [1, 35] {
                try refuseWrites(name, true)
                let store = PartnerAssetBindingStore(localCacheURL: bindingsURL)
                store.setAlbumLocalIdentifier("new-album-\(count)")
                let summary = await saver(library, store, PartnerPhotosWriteGuard(storageURL: guardURL))
                    .processItems(items(count), forceImmediate: true)
                XCTAssertTrue(summary.hadWriteFailure, "\(name), \(count)")
                XCTAssertEqual(library.written, [], "\(name), \(count)")
                try refuseWrites(name, false)
            }
        }
        // After a restart with room again, each is saved once.
        let summary = await saver(
            library, PartnerAssetBindingStore(localCacheURL: bindingsURL), PartnerPhotosWriteGuard(storageURL: guardURL)
        ).processItems(items(35), forceImmediate: true)
        XCTAssertFalse(summary.hadWriteFailure)
        XCTAssertEqual(library.written.count, 35)
        XCTAssertEqual(Set(library.written).count, 35)
    }

    func testARefusalInsideTheChangeBlockIsReportedAndWrittenLater() async throws {
        let library = ListFilesLibraryClient()
        let store = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        let writeGuard = PartnerPhotosWriteGuard(storageURL: guardURL)
        let file = changes("guard")
        let aside = folder.appending(path: "aside")
        library.beforeWriting = {
            try? FileManager.default.moveItem(at: file, to: aside)
            try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        let first = await saver(library, store, writeGuard).processItems(items(1))
        XCTAssertTrue(first.hadWriteFailure)
        library.beforeWriting = nil
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: aside, to: file)
        XCTAssertTrue(writeGuard.saveChanges())
        XCTAssertTrue(PartnerPhotosWriteGuard(storageURL: guardURL).contains("local-\(items(1)[0].mediaID)"))
    }

    /// Stopped before the cloud ID came: the next launch makes the synced
    /// binding, and the disk says so only after the library has it.
    @MainActor
    func testASyncedBindingIsSavedBeforeItsPendingMarkGoes() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let library = ListFilesLibraryClient()
        let bindings = bindingsURL
        _ = await saver(
            library, PartnerAssetBindingStore(localCacheURL: bindings), PartnerPhotosWriteGuard(storageURL: guardURL)
        ).processItems(items(3), in: ModelContext(container))
        XCTAssertEqual(PartnerAssetBindingStore(localCacheURL: bindings).pendingCloudIDPromotions().count, 3)

        library.givesCloudIDs = true
        let pendingAtSave = ListFilesCounts()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { _ in
            pendingAtSave.add(PartnerAssetBindingStore(localCacheURL: bindings).pendingCloudIDPromotions().count)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        // The three have nothing left to do but this; the other two are new.
        for (count, expected) in [(3, [3]), (5, [3, 2])] {
            let summary = await saver(
                library, PartnerAssetBindingStore(localCacheURL: bindings), PartnerPhotosWriteGuard(storageURL: guardURL)
            ).processItems(items(count), in: ModelContext(container))
            XCTAssertFalse(summary.hadWriteFailure)
            XCTAssertEqual(pendingAtSave.all, expected)
            XCTAssertEqual(PartnerAssetBindingStore(localCacheURL: bindings).pendingCloudIDPromotions(), [:])
            let synced = PartnerAssetBindingStore(localCacheURL: nil)
            synced.hydrate(from: ModelContext(container))
            XCTAssertEqual(synced.allBindings().count, count)
        }
        XCTAssertEqual(library.written.count, 5)
    }

    /// Without a library save in between, a restart knows nothing but the
    /// pending mark: the person's own photo must not become one Moments wrote.
    @MainActor
    func testAMatchedPhotoStaysThePersonsOwnAfterARestart() async throws {
        let store = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        let writeGuard = PartnerPhotosWriteGuard(storageURL: guardURL)
        writeGuard.register("written-by-moments")
        for (mediaID, localID, cloud) in [("m1", "own", "cloud-own"), ("m2", "own-2", ""), ("m3", "written-by-moments", "c3")] {
            let matched = PartnerAssetBinding(
                mediaID: mediaID, cloudIdentifier: cloud, origin: .matchedExisting, mediaKindRaw: "photo", updatedAt: t0
            )
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            try store.recordBinding(
                matched, localIdentifier: localID, writeGuard: writeGuard, in: ModelContext(container), save: false
            )
        }
        store.saveChanges()

        let library = ListFilesLibraryClient()
        library.givesCloudIDs = true
        let restarted = PartnerAssetBindingStore(localCacheURL: bindingsURL)
        let guardAgain = PartnerPhotosWriteGuard(storageURL: guardURL)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let done = await saver(library, restarted, guardAgain).retryPendingCloudIDPromotions(in: ModelContext(container))
        XCTAssertTrue(done)
        XCTAssertEqual(restarted.binding(for: "m1")?.origin, .matchedExisting)
        XCTAssertEqual(restarted.binding(for: "m2")?.origin, .matchedExisting)
        XCTAssertEqual(restarted.binding(for: "m3")?.origin, .savedByMoments)
        XCTAssertFalse(guardAgain.shouldSkipImportEcho(localIdentifier: "own", bindingStore: restarted))
        XCTAssertFalse(guardAgain.contains("own-2"))
        XCTAssertEqual(restarted.pendingCloudIDPromotions(), [:])
    }

    private func items(_ count: Int) -> [PartnerMediaDescriptor] {
        (0..<count).map { PartnerMediaDescriptor(mediaID: "partner-photo-number-\($0)", captureDate: t0, width: 10, height: 10) }
    }

    private func saver(
        _ library: ListFilesLibraryClient, _ store: PartnerAssetBindingStore, _ writeGuard: PartnerPhotosWriteGuard
    ) -> PartnerPhotosAutoSaver {
        // Not a picture: the saver then saves it without looking for a twin.
        let preview = folder.appending(path: "preview.jpg")
        try? Data("synthetic".utf8).write(to: preview)
        return PartnerPhotosAutoSaver(
            libraryClient: library, dedupBackend: ListFilesNoTwins(), albumClient: ListFilesAlbumClient(),
            bindingStore: store, writeGuard: writeGuard,
            conditionProvider: { PartnerAutoSaveConditions(isExpensive: false, isConstrained: false, isLowPowerMode: false) },
            previewURLProvider: { _ in preview }, motionClipURLProvider: { _ in nil },
            batchYieldNanoseconds: 0, now: { [t0] in t0 }, onSyncedAlbumCloudID: { _ in }
        )
    }
}

private final class ListFilesLibraryClient: PartnerPhotosLibraryClient, @unchecked Sendable {
    private let lock = NSLock()
    private var photos: [String] = []
    private var answers: [Bool] = []
    /// These are set before the saver runs.
    var beforeWriting: (@Sendable () -> Void)?
    var givesCloudIDs = false
    var whenAskedForCloudIDs: (@Sendable ([String]) -> Bool)?

    var written: [String] { lock.withLock { photos } }
    var answersWhenAsked: [Bool] { lock.withLock { answers } }

    func permissionState() -> PartnerPhotosPermissionState { .authorized }
    func requestReadWritePermission() async -> PartnerPhotosPermissionState { .authorized }
    func localIdentifiers(forCloudIdentifiers cloudIdentifiers: [String]) async -> [String: String] { [:] }
    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        if let whenAskedForCloudIDs {
            let answer = whenAskedForCloudIDs(localIdentifiers)
            lock.withLock { answers.append(answer) }
        }
        guard givesCloudIDs else { return [:] }
        return Dictionary(uniqueKeysWithValues: localIdentifiers.map { ($0, "cloud-\($0)") })
    }
    func assetExists(localIdentifier: String) async -> Bool {
        lock.withLock { photos.contains { "local-\($0)" == localIdentifier } }
    }
    func existingAssetLocalIdentifiers(among localIdentifiers: [String]) async -> Set<String> {
        let all: Set<String> = lock.withLock { Set(photos.map { "local-\($0)" }) }
        return all.intersection(localIdentifiers)
    }
    func writeBatch(
        _ payloads: [PartnerPhotoWritePayload], albumLocalIdentifier: String, writeGuard: PartnerPhotosWriteGuard
    ) async throws -> [String: String] {
        beforeWriting?()
        writeGuard.register(payloads.map { "local-\($0.mediaID)" })
        lock.withLock { photos += payloads.map(\.mediaID) }
        return Dictionary(uniqueKeysWithValues: payloads.map { ($0.mediaID, "local-\($0.mediaID)") })
    }
}

private final class ListFilesCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int] = []
    var all: [Int] { lock.withLock { counts } }
    func add(_ count: Int) { lock.withLock { counts.append(count) } }
}

private struct ListFilesNoTwins: PartnerPhotosDedupBackend {
    func fetchCandidates(kind: MediaKind, around date: Date, windowSeconds: TimeInterval) async -> [LocalPhotoCandidate] { [] }
    func offlineCGImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> CGImage? { nil }
    func offlineVideoFrames(forLocalIdentifier localIdentifier: String, fractions: [Double]) async -> [CGImage]? { nil }
}

private struct ListFilesAlbumClient: PartnerPhotosAlbumClient {
    func albumExists(localIdentifier: String) async -> Bool { true }
    func resolveAlbumLocalIdentifier(cloudIdentifier: String) async -> String? { nil }
    func findAlbumLocalIdentifier(titled title: String) async -> String? { "album" }
    func createAlbum(titled title: String) async throws -> String { "album" }
    func cloudIdentifier(forAlbumLocalIdentifier localIdentifier: String) async -> String? { nil }
}
