import Foundation
import Testing
@testable import MomentsCore

@Suite struct FriendChapterReadingTests {
    private let gmt = TimeZone(secondsFromGMT: 0)!

    private func photo(_ id: String, _ time: String?, offset: Int? = nil) -> FriendChapter.Photo {
        FriendChapter.Photo(id: id, takenAt: time.flatMap { ISO8601DateFormatter().date(from: $0) }, timeZoneOffset: offset)
    }

    private func words(_ id: String, on photoID: String?) -> FriendChapter.Words {
        FriendChapter.Words(id: id, photoID: photoID, authorID: "a", text: id, writtenAt: .distantPast, canEdit: false, canDelete: false)
    }

    private func reading(_ photos: [FriendChapter.Photo], _ words: [FriendChapter.Words] = []) -> FriendChapterReading {
        FriendChapterReading(
            FriendChapter(id: "c", role: .guest, name: "C", state: .upToDate, people: [], photos: photos, words: words), timeZone: gmt
        )
    }

    @Test func aDayIsTheOneWhereThePhotoWasTaken() {
        // 23:30 GMT is already the next morning in Kyoto.
        let result = reading([photo("a", "2026-11-28T23:30:00Z", offset: 540), photo("b", "2026-11-29T03:00:00Z", offset: 540), photo("c", "2026-12-01T10:00:00Z")])
        #expect(result.days.map(\.photoCount) == [2, 1])
        #expect(result.firstDay == ISO8601DateFormatter().date(from: "2026-11-29T00:00:00Z"))
        #expect(result.dayCount == 3)
    }

    @Test func photosWithWordsAreLargeAndTheRestTwoInARow() {
        let day = "2026-11-29T10:00:00Z"
        let result = reading(["a", "b", "c", "d", "e"].map { photo($0, day) }, [words("w", on: "d"), words("whole", on: nil), words("gone", on: "x")])
        #expect(result.days.count == 1)
        #expect(result.days[0].blocks.map(\.id) == ["a", "c", "d", "e"])
        #expect(result.photos.map(\.id) == ["a", "b", "c", "d", "e"])
        #expect(result.chapterWords.map(\.id) == ["whole"])
    }

    @Test func photosWithoutADateComeLastAndDontCount() {
        let result = reading([photo("x", nil), photo("a", "2026-11-29T10:00:00Z")])
        #expect(result.photos.map(\.id) == ["a", "x"])
        #expect(result.lastDay == result.firstDay)
        #expect(result.dayCount == 1)
        #expect(reading([]).dayCount == 0)
        #expect(reading([photo("x", nil)]).dayCount == 0)
    }
}
