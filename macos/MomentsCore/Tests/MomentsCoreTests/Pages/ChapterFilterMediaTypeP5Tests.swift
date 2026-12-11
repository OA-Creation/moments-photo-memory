import Foundation
import XCTest
@testable import MomentsCore

/// Pure `MomentsCore` tests for iPhone media-type filtering (`ChapterMediaTypeFilter`)
/// across `ChapterFilter` and `ChapterReadFilter` (Item 85 Wave 1 Package P5).
final class ChapterFilterMediaTypeP5Tests: XCTestCase {
    func testChapterFilterMediaTypeAllPhotosVideosAndClear() {
        let entries = [
            ChapterFilterEntry(
                id: "ch-1",
                photos: [
                    ChapterPhotoFilterFact(id: "p1", hasWrittenMemory: true, isFavorite: true, personIDs: ["alex"], isVideo: false),
                    ChapterPhotoFilterFact(id: "v1", hasWrittenMemory: false, isFavorite: true, personIDs: ["alex", "sam"], isVideo: true),
                ]
            ),
            ChapterFilterEntry(
                id: "ch-2",
                photos: [
                    ChapterPhotoFilterFact(id: "v2", hasWrittenMemory: true, isFavorite: false, personIDs: ["sam"], isVideo: true),
                ]
            ),
        ]

        XCTAssertEqual(ChapterFilter.none.evaluate(entries: entries).matchingPhotoCount, 3)

        let photosOnly = ChapterFilter(mediaType: .photos)
        XCTAssertEqual(photosOnly.activeCount, 1)
        let photosResult = photosOnly.evaluate(entries: entries)
        XCTAssertEqual(photosResult.matchingChapterIDs, ["ch-1"])
        XCTAssertEqual(photosResult.matchingPhotoCount, 1)

        var videosOnly = ChapterFilter(mediaType: .videos)
        XCTAssertEqual(videosOnly.activeCount, 1)
        let videosResult = videosOnly.evaluate(entries: entries)
        XCTAssertEqual(videosResult.matchingChapterIDs, ["ch-1", "ch-2"])
        XCTAssertEqual(videosResult.matchingPhotoCount, 2)

        videosOnly.favoritesOnly = true
        XCTAssertEqual(videosOnly.activeCount, 2)
        let favVideos = videosOnly.evaluate(entries: entries)
        XCTAssertEqual(favVideos.matchingChapterIDs, ["ch-1"])
        XCTAssertEqual(favVideos.matchingPhotoCount, 1)

        videosOnly.clear()
        XCTAssertEqual(videosOnly, .none)
        XCTAssertEqual(videosOnly.activeCount, 0)
    }

    func testChapterReadFilterMediaTypeAllPhotosVideosAndClear() {
        let photos = [
            ChapterReadPhotoInput(id: "p1", dayKey: "2026-11-27", isFavorite: true, hasOwnMemory: true, personIDs: ["alex"], isVideo: false),
            ChapterReadPhotoInput(id: "v1", dayKey: "2026-11-27", isFavorite: true, hasOwnMemory: false, personIDs: ["alex", "sam"], isVideo: true),
            ChapterReadPhotoInput(id: "v2", dayKey: "2026-11-28", isFavorite: false, hasOwnMemory: true, personIDs: ["sam"], isVideo: true),
        ]

        XCTAssertEqual(ChapterReadFilter.none.matchingIDs(in: photos), ["p1", "v1", "v2"])

        var filter = ChapterReadFilter(mediaType: .videos)
        XCTAssertEqual(filter.activeCount, 1)
        XCTAssertFalse(filter.isEmpty)
        XCTAssertEqual(filter.matchingIDs(in: photos), ["v1", "v2"])

        filter.favoritesOnly = true
        XCTAssertEqual(filter.activeCount, 2)
        XCTAssertEqual(filter.matchingIDs(in: photos), ["v1"])

        filter.mediaType = .photos
        XCTAssertEqual(filter.matchingIDs(in: photos), ["p1"])

        filter.clear()
        XCTAssertEqual(filter, .none)
        XCTAssertTrue(filter.isEmpty)
    }
}
