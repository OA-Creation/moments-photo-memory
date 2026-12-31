import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import XCTest
@testable import Moments

/// What leaves the picker for a chapter with friends: clean copies, in the
/// order picked, and nothing that tells which photos they were.
@MainActor
final class FriendAddCopiesTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendAddCopiesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A made-up photo with a place and a time in its file.
    private func photo(_ time: String?, red: CGFloat = 0.3) throws -> Data {
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: red, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image: CGImage = try XCTUnwrap(context.makeImage())
        var properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 0.5, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any],
        ]
        if let time { properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: time] as [CFString: Any] }
        let output = NSMutableData()
        let destination: CGImageDestination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func pick(_ data: Data?) -> FriendAddPick {
        FriendAddPick { () async throws -> ChapterPictureCopies.Loaded in
            guard let data else { throw CocoaError(.fileReadUnknown) }
            return ChapterPictureCopies.Loaded(content: .data(data))
        }
    }

    func testOnlyCleanCopiesAreHandedOver() async throws {
        let pictures = FriendStepPictures(folder: folder)
        let copies = FriendAddCopies(
            [pick(try photo("2026:11:29 11:00:00")), pick(nil), pick(try photo(nil, red: 0.9))], pictures: pictures
        )
        var steps: [Int] = []
        let made: [Int: FriendAddTools.Copy] = try await copies.tools.prepare([0, 1, 2]) { (done: Int) in steps.append(done) }
        XCTAssertEqual(steps, [1, 2, 3])
        XCTAssertEqual(made.keys.sorted(), [0, 2], "The one that can't be loaded is left out")
        XCTAssertEqual(copies.small.keys.sorted(), [0, 2])
        XCTAssertEqual(made[0]?.time, .taken("20261129T110000"))
        XCTAssertNil(made[2]?.time.day)

        _ = try await copies.tools.lend([0, 2]) { (photos: [FriendStep.Photo]) async throws -> FriendPostOutcome in
            XCTAssertEqual(photos.map(\.libraryID), [nil, nil])
            XCTAssertEqual(photos.map(\.picture.byteCount), [made[0]?.bytes, made[2]?.bytes])
            for photo in photos {
                let data: Data = try Data(contentsOf: pictures.file(for: photo.picture))
                let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                let found = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                XCTAssertNil(found[kCGImagePropertyGPSDictionary])
                let exif = found[kCGImagePropertyExifDictionary] as? [CFString: Any]
                XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
            }
            return .added(notThereNow: [])
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [], [], "Files were left behind")
    }

    func testCalledOffNothingIsHandedBack() async throws {
        let copies = FriendAddCopies(
            [FriendAddPick { () async throws -> ChapterPictureCopies.Loaded in
                try await Task.sleep(for: .seconds(60))
                throw CocoaError(.fileReadUnknown)
            }],
            pictures: FriendStepPictures(folder: folder)
        )
        let tools = copies.tools
        let task = Task { @MainActor in try await tools.prepare([0]) { (_: Int) in } }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("It went on")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(copies.small.isEmpty)
    }
}
