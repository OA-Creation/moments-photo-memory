import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// The files of a step are there while it is under way, and never longer.
@MainActor
final class FriendStepPicturesTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendStepPicturesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func copy(_ text: String, takenAt: ChapterPictureTime? = nil) -> ChapterPictureCopies.Copy {
        .init(jpeg: Data(text.utf8), pixelWidth: 3, pixelHeight: 2, takenAt: takenAt)
    }

    private var left: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    func testTheFilesHoldTheCopiesAndGoAfterSuccessAndFailure() async throws {
        let pictures = FriendStepPictures(folder: folder)
        let photos: [FriendStep.Photo] = try await pictures.lend([("a", copy("One")), (nil, copy("Two!"))]) { photos in
            for (photo, text) in zip(photos, ["One", "Two!"]) {
                XCTAssertEqual(try Data(contentsOf: pictures.file(for: photo.picture)), Data(text.utf8))
            }
            return photos
        }
        XCTAssertEqual(photos.map(\.libraryID), ["a", nil])
        XCTAssertEqual(photos.map(\.picture.byteCount), [3, 4])
        XCTAssertEqual(left, [])
        do {
            try await pictures.lend([("a", copy("One"))]) { (_: [FriendStep.Photo]) -> Void in throw FriendNotSent.wordsChanged }
            XCTFail("no error")
        } catch { XCTAssertEqual(error as? FriendNotSent, .wordsChanged) }
        XCTAssertEqual(left, [])
    }

    func testCalledOffBeforehandNothingIsHandedOverOrLeft() async throws {
        let pictures = FriendStepPictures(folder: folder)
        let one = copy("One")
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await pictures.lend([("a", one)]) { (_: [FriendStep.Photo]) -> Void in XCTFail("handed over") }
        }
        do {
            try await task.value
            XCTFail("no error")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(left, [])
    }

    /// Two chapters, or the same picture twice in one step.
    func testAPictureStaysAsLongAsAnotherStepNeedsIt() async throws {
        let pictures = FriendStepPictures(folder: folder)
        try await pictures.lend([("a", copy("One")), ("b", copy("One"))]) { (outer: [FriendStep.Photo]) -> Void in
            try await pictures.lend([("a", copy("One")), ("c", copy("Two"))]) { (_: [FriendStep.Photo]) -> Void in
                XCTAssertEqual(left.count, 2)
            }
            XCTAssertEqual(left, [pictures.file(for: outer[0].picture).lastPathComponent])
        }
        XCTAssertEqual(left, [])
    }

    func testWhatAKilledAppLeftIsGoneAtTheNextStart() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appending(path: "old.jpg"))
        _ = FriendStepPictures(folder: folder)
        XCTAssertEqual(left, [])
    }

    func testAnotherBuildHasAFolderOfItsOwn() throws {
        XCTAssertNotEqual(FriendStepPictures.folder(of: "a.app"), FriendStepPictures.folder(of: "a.app.test"))
    }

    func testTheTimeIsTheClockWhereThePhotoWasTaken() throws {
        // 2026-05-04 16:30 UTC.
        let moment = Date(timeIntervalSince1970: 1_777_912_200)
        let tokyo: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        func time(_ taken: ChapterPictureTime?) -> FriendPhotoTime {
            FriendStepPictures.time(taken, addedAt: moment, here: tokyo)
        }
        XCTAssertEqual(time(.init(date: moment, offsetMinutes: 120)), .taken("20260504T183000"))
        XCTAssertEqual(time(.init(date: moment, isClockOnly: true)), .taken("20260504T163000"))
        XCTAssertEqual(time(.init(date: moment)), .taken("20260505T013000"))
        XCTAssertEqual(time(nil), .undated(added: "20260504T163000"))
    }
}
