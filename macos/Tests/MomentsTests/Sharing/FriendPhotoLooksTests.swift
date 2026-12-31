import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A photo of the library is known again by the clean copy that somebody put
/// into a chapter. All pictures are made up here.
@MainActor
final class FriendPhotoLooksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_777_912_200)
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendPhotoLooksTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A checkered picture; another `seed` is another one.
    private func picture(seed: UInt64, width: Int = 3000, height: Int = 2000) throws -> CGImage {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        var state: UInt64 = seed
        let (columns, rows) = (9, 8)
        for row in 0..<rows {
            for column in 0..<columns {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let gray = CGFloat(state >> 56) / 255
                context.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
                context.fill(CGRect(
                    x: column * width / columns, y: row * height / rows, width: width / columns + 1, height: height / rows + 1
                ))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func jpeg(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        let destination: CGImageDestination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// Puts the clean copies of these pictures into a made-up chapter.
    private func chapter(_ images: [CGImage], at time: FriendPhotoTime) throws -> FriendChapterReading {
        let ids: [FriendPhotoID] = FriendPhotoID.newGroup(images.map { _ in time }, period: String(repeating: "a", count: 32))
        var records: [FriendStoredRecord] = []
        for (id, image) in zip(ids, images) {
            let copy = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .data(try jpeg(image)))))
            let picture = SyncAssetRef(
                sha256: SharedPreview.sha256(copy.jpeg), byteCount: copy.jpeg.count, pixelWidth: copy.pixelWidth, pixelHeight: copy.pixelHeight
            )
            try copy.jpeg.write(to: folder.appending(path: picture.sha256))
            records.append(FriendStoredRecord(
                type: "PreviewAsset", name: id.name, creator: "_ben", modifier: "_ben", created: t0, fields: ["preview": .asset(picture)]
            ))
        }
        return FriendChapterReading(records: records, zoneName: "z", me: "_anna", starter: "_ben", withPictures: true)
    }

    private func looks(_ chapter: FriendChapterReading) async -> [FriendPhotoID: FriendPhotoMatcher.Look] {
        let files: [FriendPhotoID: URL] = Dictionary(uniqueKeysWithValues: chapter.photos.map { ($0.id, folder.appending(path: $0.picture?.sha256 ?? "")) })
        return await FriendPhotoLooks.shared(chapter.photos.map(\.id), file: { files[$0] })
    }

    private func item(_ id: String, _ image: CGImage?, edit: (MediaItem) -> Void = { _ in }) -> MediaItem {
        let item = MediaItem(id: id, captureDate: t0, width: 3000, height: 2000, title: "", updatedAt: t0)
        item.localTimeZoneOffsetMinutes = 120
        item.perceptualHash = image.flatMap(PerceptualHash.dHash)
        edit(item)
        return item
    }

    func testTheCleanCopyIsKnownAgainAndAnotherPictureIsNot() async throws {
        let (first, second) = (try picture(seed: 1), try picture(seed: 2))
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        container.mainContext.insert(item("a", first))
        try container.mainContext.save()
        let own = try FriendPhotoLooks.own(["a", "gone"], in: container)
        XCTAssertEqual(own.map(\.libraryID), ["a"])
        XCTAssertEqual(own.map(\.time), [.taken("20260504T183000")])

        let same = try chapter([first], at: own[0].time)
        let found = FriendPhotoMatcher.matches(own, in: same, looks: await looks(same))
        XCTAssertEqual(found, ["a": .sure(same.photos[0].id)])
        let other = try chapter([second], at: own[0].time)
        let asked = FriendPhotoMatcher.matches(own, in: other, looks: await looks(other))
        XCTAssertEqual(asked, ["a": .ask([other.photos[0].id])])
    }

    func testAPictureThatCannotBeOpenedHasNoLook() async throws {
        let chapter = try chapter([try picture(seed: 1)], at: .undated(added: nil))
        let gone = await FriendPhotoLooks.shared(chapter.photos.map(\.id), file: { _ in nil })
        XCTAssertEqual(gone, [:])
        let broken: URL = folder.appending(path: "broken")
        try Data("no picture".utf8).write(to: broken)
        let unreadable = await FriendPhotoLooks.shared(chapter.photos.map(\.id), file: { _ in broken })
        XCTAssertEqual(unreadable, [:])
    }

    func testVideosAndDeletedPhotosAreLeftOutAndAFileDateIsNoTime() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        context.insert(item("video", nil) { $0.kind = .video })
        context.insert(item("deleted", nil) { $0.deletedAt = t0 })
        context.insert(item("file", nil) { $0.timeConfidenceRaw = ImportTimeConfidence.low.rawValue })
        context.insert(item("corrected", nil) {
            $0.timeConfidenceRaw = ImportTimeConfidence.low.rawValue
            $0.userCorrectedCaptureDateUTC = t0.addingTimeInterval(3600)
        })
        try context.save()
        let own = try FriendPhotoLooks.own(["video", "deleted", "file", "corrected"], in: container)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: own.map { ($0.libraryID, $0.time) }), [
            "file": .undated(added: nil), "corrected": .taken("20260504T193000")
        ])
        XCTAssertEqual(own.compactMap(\.look.hash), [])
    }
}
