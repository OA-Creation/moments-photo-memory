import XCTest
@testable import MomentsCore

final class PreviewMissesTests: XCTestCase {
    private let photo = PreviewMisses.Picture(folder: "/a", id: "photo", isInPhotos: true)
    private let file = PreviewMisses.Picture(folder: "/a", id: "file", isInPhotos: false)
    private let start = ContinuousClock.now

    private func after(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }

    private func missed(_ pictures: PreviewMisses.Picture...) -> PreviewMisses {
        var misses = PreviewMisses()
        for picture in pictures { misses.missed(picture, source: 1, news: misses.news, now: start) }
        return misses
    }

    func testOnlyWhatWasMissedWaits() {
        XCTAssertFalse(PreviewMisses().waits(photo, source: 1, now: start))
        let misses = missed(photo)
        XCTAssertTrue(misses.waits(photo, source: 1, now: after(59)))
        XCTAssertFalse(misses.waits(file, source: 1, now: start))
        let elsewhere = PreviewMisses.Picture(folder: "/b", id: "photo", isInPhotos: true)
        XCTAssertFalse(misses.waits(elsewhere, source: 1, now: start), "another library asks for itself")
    }

    func testEachWaitIsTwiceAsLongUpToSixHoursAndNoneIsForGood() {
        var misses = PreviewMisses()
        var now = start
        var waits: [Int] = []
        for _ in 0..<80 {
            misses.missed(photo, source: 1, news: misses.news, now: now)
            var seconds = 0
            while misses.waits(photo, source: 1, now: now.advanced(by: .seconds(seconds))) { seconds += 60 }
            waits.append(seconds)
            now = now.advanced(by: .seconds(seconds))
        }
        XCTAssertEqual(Array(waits.prefix(11)), [60, 120, 240, 480, 960, 1_920, 3_840, 7_680, 15_360, 21_600, 21_600])
        XCTAssertEqual(waits.last, 21_600)
    }

    func testTwoAsksAtOnceCountAsOneMiss() {
        var misses = missed(photo)
        misses.missed(photo, source: 1, news: misses.news, now: after(1))
        XCTAssertFalse(misses.waits(photo, source: 1, now: after(60)))
    }

    func testAnotherFileSizeOrAccessIsLookedAtRightAway() {
        var misses = missed(photo)
        XCTAssertFalse(misses.waits(photo, source: 2, now: after(1)))
        misses.missed(photo, source: 2, news: misses.news, now: after(1))
        XCTAssertTrue(misses.waits(photo, source: 2, now: after(60)))
        XCTAssertFalse(misses.waits(photo, source: 2, now: after(61)), "counted from the start again")
    }

    func testWhatPhotosHasAnewIsLookedAtRightAway() {
        let other = PreviewMisses.Picture(folder: "/a", id: "other", isInPhotos: true)
        var misses = missed(photo, other, file)
        misses.photosChanged(["photo", "file", "unknown"])
        XCTAssertFalse(misses.waits(photo, source: 1, now: after(1)))
        XCTAssertTrue(misses.waits(other, source: 1, now: after(1)))
        XCTAssertTrue(misses.waits(file, source: 1, now: after(1)), "the same id, but not a photo in Photos")
    }

    func testAPictureThatCameWhileItWasLookedForIsNotKeptAsMissing() {
        var misses = PreviewMisses()
        let before = misses.news
        misses.photosChanged(["photo"])
        misses.missed(photo, source: 1, news: before, now: start)
        XCTAssertFalse(misses.waits(photo, source: 1, now: after(1)))
        XCTAssertTrue(misses.isEmpty)
    }

    func testAConnectedDiskBringsBackFilesOnly() {
        var misses = missed(photo, file)
        misses.diskConnected()
        XCTAssertFalse(misses.waits(file, source: 1, now: after(1)))
        XCTAssertTrue(misses.waits(photo, source: 1, now: after(1)))
    }

    func testMadeAndSyncNowForget() {
        var misses = missed(photo, file)
        misses.made(photo)
        XCTAssertFalse(misses.waits(photo, source: 1, now: after(1)))
        misses.lookAgainAtAll()
        XCTAssertTrue(misses.isEmpty)
    }
}
