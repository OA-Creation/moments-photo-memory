import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
#if os(macOS)
@testable import Moments
#else
@testable import MomentsPhone
#endif

/// The app's side of making a drawn film. Synthetic library, no AI and no network.
@MainActor
final class DrawnFilmWorkshopTests: XCTestCase {
    private func library() throws -> (container: ModelContainer, photo: MediaItem) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let photo = MediaItem(id: "photo-1", captureDate: Date(timeIntervalSince1970: 951_998_400), width: 1200, height: 800, title: "one", localDayKey: "2000-03-02")
        container.mainContext.insert(photo)
        return (container, photo)
    }

    func testAKeptKeyIsNotUsedWhileAIIsOffOrStaysOnTheDevice() {
        var settings = AISettings()
        settings.engine = .cloud
        settings.provider = .claude
        settings.model = "claude-opus-5-5"
        let key: (CloudProvider) -> String? = { _ in "kept-key" }
        XCTAssertNotNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key))
        settings.enabled = false
        XCTAssertNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key), "AI is off")
        settings.enabled = true
        settings.engine = .onDevice
        XCTAssertNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key), "the model on the device is chosen")
    }

    func testWithNoModelNamedAFilmUsesOpusAndNotesStayWithHaiku() throws {
        let key: (CloudProvider) -> String? = { _ in "test-key" }
        var old = AISettings()
        old.enabled = true
        old.engine = .cloud
        old.provider = .claude
        var custom: AISettings = old
        custom.provider = .openAICompatible
        custom.baseURL = "https://api.anthropic.com/v1"
        custom.keyHost = AIKeyGuard.tie(for: custom.baseURL)
        for var settings in [old, custom] {
            settings.model = " "
            let film: AIEndpoint = try XCTUnwrap(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key))
            XCTAssertEqual(film.model, "claude-opus-5-6")
            XCTAssertEqual(film.reasoningEffort, .low)
            let cost: ClosedRange<Double> = try XCTUnwrap(DrawnFilmPrice.range(endpoint: film, films: []))
            XCTAssertEqual(cost.lowerBound, 0.96, accuracy: 0.001, "the page tells Opus's price")
            let notes: AIEndpoint = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: key).get()
            XCTAssertEqual(notes.model, "claude-haiku-5-5")
            let all: [AIEndpoint] = DrawnFilmWorkshop.connectedAIs(settings: settings, apiKey: key, startingAt: nil)
            XCTAssertEqual(all.map(\.model), ["claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
            let later: [AIEndpoint] = DrawnFilmWorkshop.connectedAIs(settings: settings, apiKey: key, startingAt: all[2])
            XCTAssertEqual(later.map(\.model), ["claude-sonnet-5-5", "claude-haiku-5-5"], "starts from the model the key could use")
            let anotherKey: [AIEndpoint] = DrawnFilmWorkshop.connectedAIs(settings: settings, apiKey: { _ in "new-key" }, startingAt: all[2])
            XCTAssertEqual(anotherKey.count, 4, "another key starts over")
            settings.reasoningEffort = "high"
            XCTAssertEqual(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key)?.reasoningEffort, .low, "that was set for the notes")
            settings.model = "claude-haiku-5-5"
            XCTAssertEqual(DrawnFilmWorkshop.connectedAIs(settings: settings, apiKey: key, startingAt: all[2]).count, 1)
            XCTAssertEqual(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key)?.model, "claude-haiku-5-5", "a model that was named stays")
        }
        custom.baseURL = "https://ai.example.org/v1"
        custom.keyHost = AIKeyGuard.tie(for: custom.baseURL)
        custom.model = ""
        XCTAssertNil(DrawnFilmWorkshop.connectedAI(settings: custom, apiKey: key), "another service has no model of ours")
    }

    func testNothingMoreIsSentOnceTheAIIsOffOrAnother() async throws {
        let film = AIEndpoint.anthropic(apiKey: "test-key", model: "a")
        let request = URLRequest(url: film.url)
        struct Sent: Error {}
        func sends(connected: AIEndpoint?) async throws -> Bool {
            do {
                _ = try await DrawnFilmWorkshop.send(request, to: film, connected: connected, open: { _ in throw Sent() })
                return true
            } catch is Sent {
                return true
            } catch let failure as AIFailure {
                XCTAssertEqual(failure.kind, .notSetUp)
                return false
            }
        }
        let stillOn: Bool = try await sends(connected: .anthropic(apiKey: "test-key", model: "b"))
        XCTAssertTrue(stillOn, "the same service, another model")
        let anotherKey: Bool = try await sends(connected: .anthropic(apiKey: "new-key", model: "a"))
        XCTAssertFalse(anotherKey, "the key was replaced")
        let off: Bool = try await sends(connected: nil)
        XCTAssertFalse(off)
        let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.org/v1/chat/completions")!, apiKey: "test-key", model: "a")
        let elsewhere: Bool = try await sends(connected: other)
        XCTAssertFalse(elsewhere)
    }

    func testTheOthersPhotosGoOnlyWhileTheChapterIsSharedForSure() {
        func isShared(_ phase: SharingController.Phase, chosen: Set<String> = [], received: Set<String> = []) -> Bool {
            DrawnFilmWorkshop.isCertainlyShared("a", phase: phase, chosen: chosen, received: received)
        }
        XCTAssertTrue(isShared(.shared(isOwner: true), chosen: ["a"]))
        XCTAssertFalse(isShared(.shared(isOwner: true), received: ["a"]), "taken out of the share, still on its way")
        XCTAssertTrue(isShared(.shared(isOwner: false), received: ["a"]))
        XCTAssertFalse(isShared(.shared(isOwner: false), chosen: ["a"]))
        XCTAssertFalse(isShared(.checking, chosen: ["a"], received: ["a"]))
        XCTAssertFalse(isShared(.notShared, chosen: ["a"], received: ["a"]))
        XCTAssertFalse(DrawnFilmWorkshop.isCertainlyShared("a", sharing: nil))
    }

    func testAChapterIsReadWithThePhotosItHasNow() throws {
        let (container, photo) = try library()
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        context.insert(trip)
        photo.trip = trip
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("trip-1", container: container)?.orderedItems.map(\.id), ["photo-1"])
        photo.deletedAt = Date(timeIntervalSince1970: 951_998_500)
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("trip-1", container: container)?.orderedItems.count ?? 0, 0)
        XCTAssertNil(try DrawnFilmWorkshop.trip("trip-2", container: container))
    }

    /// A chapter synced from the Mac: its photo has no Photos identifier of
    /// this device, and no small picture here until somebody asks for it.
    private func syncedChapter(isOwn: Bool = true, isShared: Bool = false) throws -> DrawnFilmGathering.Chapter {
        let (container, photo) = try library()
        let context: ModelContext = container.mainContext
        photo.id = "synced-\(UUID().uuidString)"
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = isOwn ? MomentsAccount.localID : "partner"
        photo.photosCloudIdentifier = "cloud-1"
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        context.insert(trip)
        photo.trip = trip
        try context.save()
        let read: TimelineTrip = try XCTUnwrap(DrawnFilmWorkshop.trip("trip-1", container: container))
        return try DrawnFilmGathering.chapter(read, isShared: isShared, container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook())
    }

    private func pack(_ chapter: DrawnFilmGathering.Chapter, _ cache: ThumbnailCache, patience: Duration = .seconds(20)) async throws -> DrawnFilmGathering.Packed {
        try await DrawnFilmGathering.pack(chapter, thumbnail: DrawnFilmGathering.thumbnails(patience: patience, cache: cache))
    }

    func testAPhotoFromTheMacIsDrawnFromICloudPhotos() async throws {
        let photos = CloudOnlyPhotos()
        let cache = ThumbnailCache(directory: nil, photos: photos, fetchOwnPreview: { _ in nil })
        let packed = try await pack(try syncedChapter(), cache)
        XCTAssertEqual(packed.packet.facts.photos.count, 1)
        XCTAssertEqual(packed.pictures.count, 1)
        XCTAssertNil(packed.obstacle)
        XCTAssertEqual(photos.asked, ["local-1", "local-1", "local-1 iCloud"], "what is on the device comes first")

        let away = ThumbnailCache(directory: nil, photos: CloudOnlyPhotos(isOffline: true), fetchOwnPreview: { _ in nil })
        let none = try await pack(try syncedChapter(), away)
        XCTAssertEqual(none.obstacle?.readiness, .picturesAway, "the chapter has a photo, so the page may not say it has none")
    }

    /// Fetching takes a while: what is deleted meanwhile does not go.
    func testAPhotoDeletedWhileThePicturesComeStaysHome() async throws {
        let (container, photo) = try library()
        let context: ModelContext = container.mainContext
        let other = MediaItem(id: "photo-2", captureDate: Date(timeIntervalSince1970: 952_084_800), width: 1200, height: 800, title: "two", localDayKey: "2000-03-03")
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        context.insert(other)
        context.insert(trip)
        for item in [photo, other] { item.trip = trip }
        context.insert(Memory(text: "Gone", authorAccountID: MomentsAccount.localID, mediaItem: photo))
        try context.save()
        let packed = try await DrawnFilmWorkshop.packed("trip-1", isShared: false, keeping: nil, container: container) { (source: ThumbnailSource) async -> CGImage? in
            if source.id == "photo-1" {
                await MainActor.run {
                    photo.deletedAt = .now
                    try? context.save()
                }
            }
            return CloudOnlyPhotos.image()
        }
        XCTAssertEqual(Array(packed.packet.photoIDs.values), ["photo-2"])
        XCTAssertEqual(packed.pictures.count, 1)
        XCTAssertFalse(try packed.packet.json().contains("Gone"))
    }

    /// Without access to Photos a cell shows the preview in one's own iCloud; so does a film.
    func testAPhotoFromTheMacIsDrawnFromItsPreview() async throws {
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(ChapterCoverLooks.jpeg(try XCTUnwrap(CloudOnlyPhotos.image()), maximumPixels: 1024)).write(to: file)
        let cache = ThumbnailCache(directory: nil, photos: nil, fetchOwnPreview: { _ in file })
        let packed = try await pack(try syncedChapter(), cache)
        XCTAssertEqual(packed.pictures.count, 1)
    }

    func testThePartnersPhotoIsNeverFetched() async throws {
        let cache = ThumbnailCache(directory: nil, photos: CloudOnlyPhotos(), fetchOwnPreview: { _ in
            XCTFail("asked for the partner's photo")
            return nil
        })
        let shared = try await pack(try syncedChapter(isOwn: false, isShared: true), cache)
        XCTAssertEqual(shared.obstacle?.readiness, .picturesAway)
        let alone = try await pack(try syncedChapter(isOwn: false), cache)
        XCTAssertEqual(alone.obstacle?.readiness, .onlyTheirs)
    }

    func testAnICloudThatNeverAnswersDoesNotHoldThePage() async throws {
        let cache = ThumbnailCache(directory: nil, photos: nil, fetchOwnPreview: { _ in
            // Not even cancelling ends it, as with a request already under way.
            await Task.detached { try? await Task.sleep(for: .seconds(30)) }.value
            return nil
        })
        let start: ContinuousClock.Instant = .now
        let packed = try await pack(try syncedChapter(), cache, patience: .milliseconds(200))
        XCTAssertEqual(packed.obstacle?.readiness, .picturesAway)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
    }

    func testFilmsGoThirtyDaysAfterTheirChapter() throws {
        let (container, _) = try library()
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        let group = UserGroup(id: "event-1", name: "Synthetic event", kind: .chapter)
        context.insert(trip)
        context.insert(group)
        try context.save()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("films-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = DrawnFilmShelf(library: folder)
        let start = Date(timeIntervalSince1970: 951_998_400)
        for id in ["trip-1", group.chapterPageID] {
            try shelf.save(DrawnFilmShelf.Making(chapterID: id, filmID: UUID(), startedAt: start, photoIDs: [:], model: "test"))
        }
        let late: Date = start.addingTimeInterval(RecentlyDeleted.retention)
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: start), [])
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late), [], "both chapters are there")
        context.delete(trip)
        try context.save()
        for day in 0..<RecentlyDeleted.retentionDays {
            XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late.addingTimeInterval(Double(day) * 86_400)), [])
        }
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late.addingTimeInterval(RecentlyDeleted.retention)), ["trip-1"])
        XCTAssertEqual(shelf.films(of: group.chapterPageID).count, 1)
    }

    func testAChapterThatIsNoTripIsReadToo() throws {
        let (container, _) = try library()
        let context: ModelContext = container.mainContext
        let group = UserGroup(id: "event", name: "Synthetic event", kind: .chapter)
        context.insert(group)
        context.insert(UserGroupItem(groupID: "event", mediaID: "photo-1"))
        context.insert(UserGroupItem(groupID: "event", mediaID: "photo-2", excluded: true))
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("chapter.event", container: container)?.orderedItems.map(\.id), ["photo-1"])
    }

    func testStillsAreLaidOutInOrderAndSmallEnoughToSend() throws {
        let stills: [Data] = try (0..<7).map { index in
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 256, height: 144, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            // The second still is white, the others black.
            context.setFillColor(gray: index == 1 ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 144))
            return try XCTUnwrap(ChapterCoverLooks.jpeg(try XCTUnwrap(context.makeImage()), maximumPixels: 256))
        }
        let sheets: [DrawnFilmPicture] = DrawnFilmSheet.sheets(of: stills)
        XCTAssertEqual(sheets.count, 2)
        let first: CGImage = try XCTUnwrap(ImageDecoding.image(from: sheets[0].jpeg))
        XCTAssertEqual([first.width, first.height], [512, 432])
        XCTAssertLessThan(try brightness(of: first, x: 128, y: 72), 40, "first cell, top left")
        XCTAssertGreaterThan(try brightness(of: first, x: 384, y: 72), 215, "second cell, top right")
        XCTAssertLessThan(try brightness(of: first, x: 384, y: 360), 40)
    }

    /// `x` and `y` count from the top left.
    private func brightness(of image: CGImage, x: Int, y: Int) throws -> Int {
        let part: CGImage = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var pixel: [UInt8] = [0]
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[0])
    }

    func testOnlyAFilmThatEndedByItselfIsTold() {
        XCTAssertNotNil(DrawnFilmWords.notification(.done))
        XCTAssertNotNil(DrawnFilmWords.notification(.stopped(.offline)))
        XCTAssertNil(DrawnFilmWords.notification(.stopped(.byPerson)))
        XCTAssertNil(DrawnFilmWords.notification(.stopped(.interrupted)))
        XCTAssertNil(DrawnFilmWords.notification(.drawing))
    }
}

/// Apple Photos on a device where the photo itself is still in iCloud.
private final class CloudOnlyPhotos: PhotosAssetSource, DirectThumbnailImageSource, @unchecked Sendable {
    private let isOffline: Bool
    private let lock = NSLock()
    private var requests: [String] = []

    init(isOffline: Bool = false) { self.isOffline = isOffline }

    var asked: [String] { lock.withLock { requests } }
    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation { NoObservation() }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] {
        identifiers.contains("cloud-1") ? ["cloud-1": "local-1"] : [:]
    }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.withLock { requests.append(localIdentifier + (networkAccessAllowed ? " iCloud" : "")) }
        return networkAccessAllowed && !isOffline ? Self.image() : nil
    }

    static func image() -> CGImage? {
        CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
    }
}

private final class NoObservation: PhotosChangeObservation {
    func invalidate() {}
}
