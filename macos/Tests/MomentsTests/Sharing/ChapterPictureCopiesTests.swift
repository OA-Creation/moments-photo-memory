import CoreGraphics
import Foundation
import ImageIO
import os
import XCTest
@testable import Moments

/// The copies for a chapter with friends: nothing but the picture in the file,
/// the capture time beside it, and nothing left behind on the disk.
final class ChapterPictureCopiesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "ChapterPictureCopiesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A made-up photo with a place, a camera, words and a time in its file.
    private func photo(
        width: Int = 640, height: Int = 480, time: String? = "2026:05:04 18:30:00", offset: String? = "+02:00", orientation: Int = 1
    ) throws -> Data {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image: CGImage = try XCTUnwrap(context.makeImage())
        var exif: [CFString: Any] = [kCGImagePropertyExifUserComment: "SecretComment"]
        if let time { exif[kCGImagePropertyExifDateTimeOriginal] = time }
        if let offset { exif[kCGImagePropertyExifOffsetTimeOriginal] = offset }
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 0.5, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 0.25, kCGImagePropertyGPSLongitudeRef: "E",
        ]
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyGPSDictionary: gps,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "SecretCamera"],
        ]
        let output = NSMutableData()
        let destination: CGImageDestination = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func temporaryFile(_ data: Data) throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).jpg")
        try data.write(to: url)
        return url
    }

    private func filesLeft() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).count
    }

    func testTheCopyHoldsNothingButThePicture() throws {
        let original = try photo(width: 3000, height: 2000, orientation: 6)
        XCTAssertNotNil(original.range(of: Data("SecretCamera".utf8)), "the made-up photo must carry what has to go")
        let copy = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .data(original))))

        XCTAssertEqual(copy.pixelHeight, 2048, "turned upright, long side 2,048")
        XCTAssertEqual(Double(copy.pixelWidth), 1365, accuracy: 1)
        let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(copy.jpeg as CFData, nil))
        let found = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(found[kCGImagePropertyPixelWidth] as? Int, copy.pixelWidth)
        for dictionary in [
            kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary,
            kCGImagePropertyIPTCDictionary, kCGImagePropertyMakerAppleDictionary,
        ] {
            XCTAssertNil(found[dictionary], "\(dictionary)")
        }
        for secret in ["Secret", "Exif", "http://ns.adobe.com", "2026:05:04"] {
            XCTAssertNil(copy.jpeg.range(of: Data(secret.utf8)), secret)
        }
    }

    func testTheCaptureTimeComesBesideThePicture() throws {
        // 18:30 at +02:00 is 16:30 UTC.
        let moment = Date(timeIntervalSince1970: 1_777_912_200)
        let known = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .data(photo()))))
        XCTAssertEqual(known.takenAt, ChapterPictureTime(date: moment, offsetMinutes: 120))

        let noZone = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .data(photo(offset: nil)))))
        XCTAssertEqual(noZone.takenAt, ChapterPictureTime(date: moment.addingTimeInterval(7200), isClockOnly: true))

        // The date of the file is not when the photo was taken.
        let url = try temporaryFile(photo(time: nil, offset: nil))
        let none = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .temporaryFile(url))))
        XCTAssertNil(none.takenAt)

        let corrected = ChapterPictureTime(date: moment.addingTimeInterval(-86_400), offsetMinutes: 60)
        let fromLibrary = try XCTUnwrap(ChapterPictureCopies.copy(of: .init(content: .data(photo()), takenAt: corrected)))
        XCTAssertEqual(fromLibrary.takenAt, corrected, "a time corrected in the library wins")
    }

    func testPreparingKeepsTheOrderSaysWhatFailedAndLeavesNoFile() async throws {
        let small = try temporaryFile(photo(width: 300, height: 200))
        let broken = try temporaryFile(Data("not a picture".utf8))
        let large = try temporaryFile(photo(width: 800, height: 600))
        let missing = folder.appending(path: "missing.jpg")
        let steps = OSAllocatedUnfairLock<[Int]>(initialState: [])

        let prepared = try await ChapterPictureCopies.prepare(
            [small, broken, large, missing, nil],
            progress: { step in steps.withLock { $0.append(step.done) } },
            load: { url in
                guard let url else { throw URLError(.notConnectedToInternet) }
                return .init(content: .temporaryFile(url))
            }
        )
        XCTAssertEqual(prepared.copies.map(\.pixelWidth), [300, 800])
        XCTAssertEqual(prepared.failed, [1, 3, 4])
        XCTAssertEqual(steps.withLock { $0 }, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(try filesLeft(), 0, "gone after success and after failure")
    }

    func testCancellingHandsBackNothingAndLeavesNoFile() async throws {
        let first = try temporaryFile(photo())
        let second = try temporaryFile(photo())
        let loads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let task = Task {
            try await ChapterPictureCopies.prepare([first, second, first], load: { url in
                let count: Int = loads.withLock { $0 += 1; return $0 }
                // The second download ends although the person has cancelled.
                if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return .init(content: .temporaryFile(url))
            })
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled preparation must not hand back copies")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(loads.withLock { $0 }, 2)
        XCTAssertEqual(try filesLeft(), 0)
    }

    func testAFileOutsideTheTemporaryFolderIsNeverRemoved() throws {
        let temporary = folder.appending(path: "tmp", directoryHint: .isDirectory)
        let library = folder.appending(path: "tmp-library", directoryHint: .isDirectory)
        for place in [temporary, library] {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        }
        let kept = library.appending(path: "photo.jpg")
        let link = temporary.appending(path: "link.jpg")
        try photo().write(to: kept)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: kept)
        for url in [kept, link] {
            XCTAssertNotNil(ChapterPictureCopies.copy(of: .init(content: .temporaryFile(url)), temporaryFolder: temporary))
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        }
    }

    func testTheSizeIsWhatTheCopiesReallyTake() {
        func copy(_ bytes: Int) -> ChapterPictureCopies.Copy {
            .init(jpeg: Data(count: bytes), pixelWidth: 1, pixelHeight: 1, takenAt: nil)
        }
        let two = ChapterPictureCopies.Prepared(copies: [copy(1_200_000), copy(850_001)])
        XCTAssertEqual(two.byteCount, 2_050_001)
        XCTAssertEqual(two.megabytes, 2.1, accuracy: 0.0001)
        XCTAssertEqual(ChapterPictureCopies.Prepared().megabytes, 0)
    }
}
