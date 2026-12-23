import Foundation
import XCTest
@testable import MomentsCore

/// What a drawn film's packet holds, and item by item what it never holds.
/// Synthetic words, names and places only.
final class DrawnFilmPacketTests: XCTestCase {
    private typealias Source = DrawnFilmSource
    private let away = GeoPoint(latitude: 0.412345, longitude: 0.417654)

    private func photo(_ id: String, day: String? = "2000-03-02", words: [Source.Words] = [], change: (inout Source.Photo) -> Void = { _ in }) -> Source.Photo {
        var photo = Source.Photo(id: id, dayKey: day, coordinate: away, town: "Harbourtown", words: words)
        change(&photo)
        return photo
    }

    private func json(_ photos: [Source.Photo], shared: Bool = true, days: [(day: String, words: Source.Words)] = [],
                      chapter: [Source.Words] = [], ownPlaces: [GeoPoint] = []) throws -> String {
        try DrawnFilmPacket.make(Source(title: "Three days", isShared: shared, photos: photos, dayWords: days, chapterWords: chapter,
                                        ownPlaces: ownPlaces)).json()
    }

    /// The whole text, so a new field cannot slip in unseen.
    func testThePacketHoldsOnlyTheListedFacts() throws {
        let mina = Source.Who.friend(id: "PERSON-ID", name: "Mina")
        let picture = photo("PHOTO-ID/L0/001", words: [.init(isOwn: true, text: " Five minutes ", replies: [.init(isOwn: false, text: "Never five")])]) {
            $0.takenAt = Date(timeIntervalSince1970: 951_998_400)
            $0.people = [.me, .partner, mina]
        }
        let packet = DrawnFilmPacket.make(Source(title: "Three days", isShared: true, photos: [picture],
                                                 dayWords: [("2000-03-02", .init(isOwn: false, text: "Rain"))],
                                                 chapterWords: [.init(isOwn: true, text: "Again")]))
        XCTAssertEqual(try packet.json(), """
        {"days":[{"date":"2000-03-02","towns":["Harbourtown"]}],\
        "people":[{"code":"A","role":"me"},{"code":"B","role":"partner"},{"code":"C","name":"Mina","role":"friend"}],\
        "photos":[{"code":"p1","date":"2000-03-02","people":["A","B","C"],"town":"Harbourtown"}],\
        "title":"Three days",\
        "words":[{"by":"A","text":"Again"},{"by":"B","date":"2000-03-02","text":"Rain"},\
        {"by":"A","date":"2000-03-02","photo":"p1","replies":[{"by":"B","text":"Never five"}],"text":"Five minutes"}]}
        """)
        XCTAssertEqual(packet.photoIDs, ["p1": "PHOTO-ID/L0/001"], "the id stays on the device")
    }

    func testADeletedPhotoAndItsWordsStayHome() throws {
        let text = try json([photo("a"), photo("b", day: "2000-03-03", words: [.init(isOwn: true, text: "GONE")]) { $0.isDeleted = true; $0.town = "Gonetown" }])
        for word in ["GONE", "Gonetown", "2000-03-03", "p2"] { XCTAssertFalse(text.contains(word), word) }
    }

    func testAVideoSendsItsWordsButNoPicture() throws {
        let packet = DrawnFilmPacket.make(Source(title: "", isShared: true, photos: [photo("v", words: [.init(isOwn: true, text: "Waves")]) { $0.isPicture = false }]))
        XCTAssertTrue(packet.facts.photos.isEmpty)
        XCTAssertTrue(packet.photoIDs.isEmpty)
        XCTAssertEqual(packet.facts.words.map(\.text), ["Waves"])
    }

    func testWordsStillSealedNeverGoFromEitherSide() throws {
        for isOwn in [true, false] {
            let sealed = Source.Words(isOwn: isOwn, text: "SEALED", opensTogether: true, replies: [.init(isOwn: true, text: "SEALED")])
            let blank = Source.Words(isOwn: !isOwn, text: " \n")
            let waiting = try json([photo("a", words: [sealed, blank])])
            XCTAssertFalse(waiting.contains("SEALED"), "own: \(isOwn)")
            let opened = try json([photo("a", words: [sealed, .init(isOwn: !isOwn, text: "Mine too")])])
            XCTAssertTrue(opened.contains("SEALED"), "both have written")
        }
    }

    func testNothingOfThePartnersGoesFromAChapterThatIsNotShared() throws {
        let theirs = Source.Words(isOwn: false, text: "THEIRS")
        let mine = Source.Words(isOwn: true, text: "Mine", replies: [.init(isOwn: false, text: "THEIRS"), .init(isOwn: true, text: "Later")])
        let photos = [photo("a", words: [mine, theirs]), photo("b", words: [.init(isOwn: true, text: "ON THEIRS")]) { $0.isOwn = false }]
        let text = try json(photos, shared: false, days: [("2000-03-02", theirs)], chapter: [theirs])
        for word in ["THEIRS", "p2", "\"by\":\"B\""] { XCTAssertFalse(text.contains(word), word) }
        for word in ["Mine", "Later"] { XCTAssertTrue(text.contains(word), word) }
        XCTAssertTrue(try json(photos, days: [("2000-03-02", theirs)]).contains("THEIRS"), "shared: both people's words go")
    }

    func testNoCoordinateGoesAndOwnPlacesAreNotNamed() throws {
        let home = photo("home") { $0.town = "Hometown"; $0.coordinate = GeoPoint(latitude: 0.001, longitude: 0.001) }
        // The same name farther out would give it away.
        let near = photo("near", day: "2000-03-03") { $0.town = "Hometown" }
        let unsure = photo("unsure") { $0.town = "Unsuretown"; $0.coordinate = nil }
        let text = try json([home, near, unsure, photo("a")], ownPlaces: [GeoPoint(latitude: 0.002, longitude: 0.002)])
        for word in ["Hometown", "Unsuretown", "0.4", "latitude"] { XCTAssertFalse(text.contains(word), word) }
        XCTAssertTrue(text.contains("Harbourtown"))
    }

    func testAtMostTwelvePhotosSpreadOverTheDays() {
        var photos: [Source.Photo] = []
        for day in 1...6 {
            for number in 0..<20 {
                photos.append(photo("d\(day)-\(number)", day: "2000-03-0\(day)") { $0.takenAt = Date(timeIntervalSince1970: Double(day * 86_400 + number * 600)) })
            }
        }
        photos[25].words = [.init(isOwn: true, text: "This one")]
        photos[47].people = [.partner]
        // A burst of the photo with words, seconds later.
        photos[26].words = photos[25].words
        photos[26].takenAt = photos[25].takenAt?.addingTimeInterval(3)
        let source = Source(title: "", isShared: true, photos: photos)
        let packet = DrawnFilmPacket.make(source)
        let sent = Set(packet.photoIDs.values)
        XCTAssertEqual(packet.facts.photos.count, 12)
        XCTAssertEqual(packet.facts.photos.map(\.code), (1...12).map { "p\($0)" })
        XCTAssertEqual(Set(packet.facts.photos.compactMap(\.date)).count, 6)
        XCTAssertTrue(sent.isSuperset(of: [photos[25].id, photos[47].id]))
        XCTAssertFalse(sent.contains(photos[26].id))
        let again = DrawnFilmPacket.make(source, unreadable: [photos[25].id])
        XCTAssertEqual(again.facts.photos.count, 12, "another takes its place")
        XCTAssertFalse(again.photoIDs.values.contains(photos[25].id))
    }

    func testANameThePartnerTypedStaysHomeWhenTheChapterIsNotShared() {
        func title(isOwn: Bool, shared: Bool) -> String {
            DrawnFilmPacket.make(Source(title: "Our days", titleIsOwn: isOwn, isShared: shared, photos: [])).facts.title
        }
        XCTAssertEqual(title(isOwn: false, shared: false), "")
        XCTAssertEqual(title(isOwn: false, shared: true), "Our days")
        XCTAssertEqual(title(isOwn: true, shared: false), "Our days")
    }

    func testVeryMuchWritingIsCutToTheBudget() {
        let long = String(repeating: "a", count: 1_400)
        let photos = (0..<60).map { photo("\($0)", day: String(format: "2000-03-%02d", $0 / 2 + 1), words: [.init(isOwn: true, text: long + "\($0)")]) }
        let packet = DrawnFilmPacket.make(Source(title: "", isShared: true, photos: photos, chapterWords: [.init(isOwn: true, text: "Whole")]))
        XCTAssertLessThanOrEqual(packet.facts.words.reduce(0) { $0 + $1.text.count }, DrawnFilmPacket.wordsBudget)
        XCTAssertEqual(packet.facts.words.first?.text, "Whole")
        XCTAssertEqual(packet.facts.words.filter { $0.photo != nil }.count, 12, "the words of every picture sent")
    }

    /// A film that goes on: its code names photos by these codes.
    func testAFilmAlreadyBegunKeepsItsCodesAndTakesNoOtherPhoto() {
        let photos = [photo("a"), photo("b") { $0.isDeleted = true }, photo("c"), photo("new")]
        let packet = DrawnFilmPacket.make(Source(title: "", isShared: true, photos: photos), keeping: ["p1": "c", "p2": "b", "p3": "a"])
        XCTAssertEqual(packet.photoIDs, ["p1": "c", "p3": "a"])
        XCTAssertEqual(Set(packet.facts.photos.map(\.code)), ["p1", "p3"])
    }
}
