import CoreGraphics
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Starting a chapter with friends on the Mac: what is loaded from the library
/// and handed over, and that a page which goes away sends nothing more. The
/// steps themselves are in `FriendStartFlowTests` (MomentsCore).
@MainActor
final class FriendStartingTests: XCTestCase {
    private let taken = Date(timeIntervalSince1970: 1_777_912_200)
    private var folder: URL!
    private var container: ModelContainer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendStartingTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        container = try MomentsPersistence.makeContainer(inMemory: true)
    }

    override func tearDown() async throws {
        container = nil
        try? FileManager.default.removeItem(at: folder)
    }

    /// A made-up picture with a place and a camera in its file.
    private func file(_ name: String) throws -> URL {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let image: CGImage = try XCTUnwrap(context.makeImage())
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 0.5, kCGImagePropertyGPSLatitudeRef: "N"]
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: gps, kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "SecretCamera"],
        ]
        let url: URL = folder.appending(path: name)
        let target: CGImageDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return url
    }

    @discardableResult
    private func add(_ id: String, _ url: URL?, edit: (MediaItem) -> Void = { _ in }) -> MediaItem {
        let item = MediaItem(id: id, captureDate: taken, width: 640, height: 480, title: "", updatedAt: taken)
        item.localTimeZoneOffsetMinutes = 120
        item.originalBookmarkData = url.map { Data((OriginalMediaBookmark.pathFallbackPrefix + $0.path).utf8) }
        edit(item)
        container.mainContext.insert(item)
        return item
    }

    func testCopiesHoldThePictureAndTheTimeAndNothingElse() async throws {
        add("a", try file("a.jpg"))
        add("b", try file("b.jpg")) { $0.timeConfidenceRaw = ImportTimeConfidence.low.rawValue }
        add("lost", folder.appending(path: "gone.jpg"))
        add("deleted", try file("c.jpg")) { $0.deletedAt = self.taken }
        try container.mainContext.save()
        let copies = FriendStartCopies(container: container)
        let sizes: [String: Int] = try await copies.prepare(["b", "lost", "a", "deleted", "unknown"], progress: { _ in })
        XCTAssertEqual(Set(sizes.keys), ["a", "b"], "What couldn't be loaded is missing")

        let made = copies.made(of: ["a", "b"])
        XCTAssertEqual(made.map(\.libraryID), ["a", "b"])
        XCTAssertEqual(made.map(\.copy.jpeg.count), ["a", "b"].compactMap { sizes[$0] })
        XCTAssertEqual(made.first?.copy.takenAt, ChapterPictureTime(date: taken, offsetMinutes: 120))
        XCTAssertNil(try XCTUnwrap(made.last).copy.takenAt, "The date of a file isn't when it was taken")
        for item in made {
            let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(item.copy.jpeg as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            XCTAssertNil(item.copy.jpeg.range(of: Data("SecretCamera".utf8)))
        }
        // As the photo is found again in the chapter later.
        let photo: MediaItem = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "a" })
        XCTAssertEqual(FriendStepPictures.time(made.first?.copy.takenAt, addedAt: Date()), FriendPhotoLooks.time(of: photo))
    }

    func testCopiesHoldOnlyWhileThePhotosAndTheirTimesStay() async throws {
        let photo: MediaItem = add("a", try file("a.jpg"))
        add("b", try file("b.jpg"))
        try container.mainContext.save()
        let copies = FriendStartCopies(container: container)
        _ = try await copies.prepare(["a", "b"], progress: { _ in })
        XCTAssertTrue(copies.isStill)
        // The same day, another hour: the words offered don't change by it.
        photo.captureDate = taken.addingTimeInterval(3_600)
        try container.mainContext.save()
        XCTAssertFalse(copies.isStill)
        _ = try await copies.prepare(["a", "b"], progress: { _ in })
        XCTAssertTrue(copies.isStill)
        photo.deletedAt = taken
        try container.mainContext.save()
        XCTAssertFalse(copies.isStill)
    }

    func testAPhotoFromApplePhotosThatCannotBeHadIsNotTakenFromItsFile() async throws {
        // The file wouldn't have the edits made in Apple Photos.
        add("a", try file("a.jpg")) { $0.photosLocalIdentifier = "no-such-photo" }
        try container.mainContext.save()
        let sizes: [String: Int] = try await FriendStartCopies(container: container).prepare(["a"], progress: { _ in })
        XCTAssertEqual(sizes, [:])
    }

    func testWithTheSwitchOffNothingStarts() async throws {
        let host = FriendChaptersHost(), starting = FriendStarting(host: host)
        await FriendChapterFlag.$testOverride.withValue(false) {
            host.attach(to: SharingController())
            host.follow()
        }
        XCTAssertFalse(starting.isOffered)
        starting.open("c", name: "C", photos: [], container: container, sharing: nil)
        XCTAssertNil(starting.start)
        XCTAssertEqual(starting.interrupted, [])
    }

    func testAPageThatGoesAwayInAnyWaySendsNothingMore() async throws {
        let host = FriendChaptersHost(), starting = FriendStarting(host: host)
        host.model.use(FriendChaptersTools(
            canAsk: true, read: { _ in FriendShelfRead(cards: [], isWhole: true) }, requests: { [] }, forget: { _ in },
            open: { _ in .canAsk }, accept: { _ in .outdated }, ask: { _ in throw FriendNotAsked.leadsNowhere }, picture: { _, _ in nil }
        ))
        var made = 0
        starting.madeUp = { (id: String, container: ModelContainer) -> FriendStartTools in
            FriendStartTools(
                mustAsk: { false }, keepAnswer: { _ in },
                offer: { (ids: [String]) async -> FriendChapterWords? in
                    FriendChapterWords(
                        chapterID: id, starterID: "me", onlyCurrentAccount: .yes,
                        photos: ids.map { .init(id: $0, dayKey: nil, isOwn: true, recentlyDeleted: false) }, notePhotos: [:], candidates: []
                    )
                },
                isStill: { (_: FriendChapterWords) async -> Bool in
                    try? await Task.sleep(for: .seconds(30))
                    return true
                },
                prepare: { (ids: [String], _: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] in
                    Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) })
                },
                lend: { (_: [String], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
                    try await work([])
                },
                newChapter: {
                    made += 1
                    return nil
                }
            )
        }
        let photo: MediaItem = add("a", nil)
        starting.open("c", name: "C", photos: [photo], container: container, sharing: nil)
        let flow: FriendStartFlow = try XCTUnwrap(starting.start)
        try await wait(until: "photos can be chosen") { flow.page == .choose }
        await flow.next()
        XCTAssertEqual(flow.page, .confirm)
        let tap = Task { await flow.create() }
        try await wait(until: "it is being sent") { flow.page == .sending }
        // As the system closes it, by the sheet's binding.
        starting.start = nil
        await tap.value
        XCTAssertEqual(made, 0)
    }

    func testThePageNeverPromisesLessThanTheCopiesTake() {
        let words: [String] = [0, 1, 100_000, 100_001, 5_000_000, 34_999_999].map { FriendStartWords.megabytes($0) }
        let separator: String = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(words, ["0.1", "0.1", "0.1", "0.2", "5", "35"].map { $0.replacingOccurrences(of: ".", with: separator) + " MB" })
    }
}
