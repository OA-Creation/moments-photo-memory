import XCTest
@testable import MomentsCore

/// The page keeps the words of a photo that was taken out, never says that
/// something is gone when it only wasn't read, and names nobody it can't.
final class FriendChapterPageTests: XCTestCase {
    private let me = "_anna", bea = "_bea", jo = "_jo"
    private let zone = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private var records: [FriendStoredRecord] = []
    private var entries = 0

    override func setUp() {
        records = [stored("Trip", "chapter1", bea, ["name": .string("Kyoto")])]
        entries = 0
    }

    private func stored(_ type: String, _ name: String, _ by: String, _ fields: [String: SyncValue] = [:]) -> FriendStoredRecord {
        entries += 1
        return FriendStoredRecord(
            type: type, name: name, creator: by, modifier: by, created: Date(timeIntervalSince1970: Double(entries)), fields: fields
        )
    }

    private func id(_ time: String) -> FriendPhotoID {
        FriendPhotoID(name: "photo1_\(String(repeating: "a", count: 32))_\(FriendRecordName.newRandom())_1_\(time)")!
    }

    @discardableResult
    private func photo(_ time: String, by: String, inChapter: Bool = true) -> FriendPhotoID {
        let photo: FriendPhotoID = id(time)
        if inChapter { records.append(stored("PreviewAsset", photo.name, by)) }
        return photo
    }

    private func write(_ text: String, by: String, under photo: FriendPhotoID? = nil) {
        var fields: [String: SyncValue] = ["text": .string(text)]
        if let photo { fields["mediaID"] = .string(photo.name) }
        records.append(stored("Memory", FriendRecordName.newEntry(), by, fields))
    }

    private func page(names: [String: String] = ["_bea": "Bea"]) -> FriendChapterPage {
        FriendChapterPage(FriendChapterReading(records: records, zoneName: zone, me: me, starter: bea, others: [jo]), names: names)
    }

    func testPhotosStandByDayAndTimeAndThoseWithoutADateLast() {
        let late = photo("20261129T142000", by: jo), undated = photo("none", by: me)
        let early = photo("20261129T101200", by: bea), next = photo("20261201T080000", by: bea)
        write("First time here", by: bea)
        write("Tofu", by: me, under: late)
        write("Better than the rain", by: bea, under: late)
        let page = page()
        XCTAssertEqual(page.title, "Kyoto")
        XCTAssertEqual(page.starter, .named("Bea"))
        XCTAssertEqual(page.opening.map(\.text), ["First time here"])
        XCTAssertEqual(page.days.map(\.id), ["20261129", "20261201", "undated"])
        XCTAssertEqual(page.days.map(\.count), [2, 1, 1])
        XCTAssertEqual(page.days.flatMap(\.photos).map(\.photo), [early, late, next, undated])
        XCTAssertEqual(page.days[0].photos.map(\.addedBy), [.named("Bea"), .unknown], "iCloud doesn't name Jo")
        XCTAssertEqual(page.days[2].photos.map(\.addedBy), [.me])
        XCTAssertEqual(page.days[0].photos[1].words.map(\.text), ["Tofu", "Better than the rain"])
        XCTAssertEqual(page.days[0].photos[1].words.map(\.writer), [.me, .named("Bea")])
        XCTAssertEqual(page.photoCount, 4)
        XCTAssertEqual(page.cover, early)
        XCTAssertEqual(page.missing, .nothing)
        XCTAssertEqual(page.range?.count, 3)
        let clock = FriendChapterPage.calendar.dateComponents([.day, .hour, .minute], from: page.days[0].photos[1].taken!)
        XCTAssertEqual([clock.day, clock.hour, clock.minute], [29, 14, 20])
        XCTAssertNil(page.days[2].photos[0].taken)
        XCTAssertNil(page.days[2].date)
    }

    func testTheWordsOfARemovedPhotoKeepItsPlaceAndItIsNotCounted() {
        photo("20261129T101200", by: bea)
        write("The bamboo", by: me, under: photo("20261129T120000", by: bea, inChapter: false))
        photo("20261129T142000", by: bea)
        write("Alone", by: me, under: photo("20261205T120000", by: bea, inChapter: false))
        let page = page()
        XCTAssertEqual(page.days[0].photos.map(\.look), [.picture, .removed, .picture])
        XCTAssertEqual(page.days[0].photos[1].words.map(\.text), ["The bamboo"])
        XCTAssertNil(page.days[0].photos[1].addedBy)
        XCTAssertEqual(page.days.map(\.count), [2, 0])
        XCTAssertEqual(page.photoCount, 2)
        XCTAssertEqual(page.range?.count, 1, "A day with words only isn't a day of photos")
        XCTAssertEqual(page.pictures.count, 2)
    }

    func testAPhotoThatWasNotReadIsNeverCalledRemoved() {
        let photo = photo("20261129T101200", by: bea)
        records[1].isRead = false
        write("Hidden for now", by: me, under: photo)
        let page = page()
        XCTAssertEqual(page.days[0].photos.map(\.look), [.notLoaded])
        XCTAssertEqual(page.days[0].photos[0].words.map(\.text), ["Hidden for now"])
        XCTAssertEqual(page.photoCount, 1)
        XCTAssertEqual(page.missing, .partly)
        XCTAssertNil(page.cover)
    }

    func testANewerAppIsSaidWhereItMatters() {
        let newer = "photo2_\(String(repeating: "b", count: 32))_x"
        records.append(stored("PreviewAsset", newer, bea))
        var page = page()
        XCTAssertEqual(page.days.last?.photos.map(\.look), [.newerVersion])
        XCTAssertEqual(page.missing, .nothing, "Its own place says it")
        records.append(stored("Memory", "entry2_" + FriendRecordName.newRandom(), bea))
        page = self.page()
        XCTAssertEqual(page.missing, .newerVersion)
        records.append(stored("Memory", FriendRecordName.newEntry(), bea))
        page = self.page()
        XCTAssertEqual(page.missing, .partly, "Words that are damaged: another app version doesn't help")
    }

    func testWordsUnderAPhotoThatCannotBeToldStayAtTheEnd() {
        photo("20261129T101200", by: bea)
        records.append(stored("Memory", FriendRecordName.newEntry(), bea, ["text": .string("Which one?"), "mediaID": .string("x")]))
        let page = page()
        XCTAssertEqual(page.days.last?.id, "undated")
        XCTAssertEqual(page.days.last?.photos.map(\.look), [.notLoaded])
        XCTAssertEqual(page.days.last?.photos[0].words.map(\.text), ["Which one?"])
        XCTAssertEqual(page.photoCount, 1)
        XCTAssertEqual(page.days.last?.count, 0)
    }

    func testAnEmptyChapterClaimsNothing() {
        let page = page(names: ["_bea": " "])
        XCTAssertEqual(page.days, [])
        XCTAssertNil(page.range)
        XCTAssertEqual(page.starter, .unknown)
    }

    func testPhotosWithoutWordsGoInPairs() {
        for minute in 10 ... 12 { photo("20261129T10\(minute)00", by: bea) }
        write("Tea", by: me, under: photo("20261129T102000", by: bea))
        for minute in 30 ... 31 { photo("20261129T10\(minute)00", by: bea) }
        let day = page().days[0]
        XCTAssertEqual(day.rows(inPairs: true).map(\.photos.count), [2, 1, 1, 2])
        XCTAssertEqual(day.rows(inPairs: true).flatMap(\.photos), day.photos)
        XCTAssertEqual(day.rows(inPairs: false).map(\.photos.count), Array(repeating: 1, count: 6))
    }
}
