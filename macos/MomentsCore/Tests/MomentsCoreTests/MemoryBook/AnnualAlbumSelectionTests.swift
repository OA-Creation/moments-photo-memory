import Foundation
import XCTest
@testable import MomentsCore

final class AnnualAlbumSelectionTests: XCTestCase {
    private let couple = RecapCouplePeople(mePersonID: "a", partnerPersonID: "b")
    private var calendar: Calendar { RecapMomentInput.gregorianCalendar(timeZone: .gmt) }

    private func moment(_ id: String, _ seconds: Int = 0) -> RecapMomentInput {
        RecapMomentInput(id: id, captureDate: Date(timeIntervalSince1970: Double(seconds)))
    }

    func testBurstsAndSimilarRunsKeepBestButTimeAloneIsInsufficient() {
        var photos = ["a", "b", "c", "d", "e", "f", "g"].enumerated().map { moment($1, $0) }
        photos[1].isOwnFavorite = true
        photos[3].hasOwnMemory = true
        photos[6].captureDate = Date(timeIntervalSince1970: 20)
        let hashes: [String: UInt64] = ["c": 1, "d": 3, "e": .max, "g": .max]
        let stacks = photos.map { StackPhoto(id: $0.id, captureDate: $0.captureDate, perceptualHash: hashes[$0.id]) }
        let result = AnnualAlbumSelection(photos, stacks: stacks, bursts: ["a": "burst", "b": "burst"], calendar: calendar)
        XCTAssertEqual(result.picks(month: 1), ["b", "d", "e", "f", "g"])
        XCTAssertEqual(result.survivors, ["b", "d", "e", "f", "g"])
    }

    func testRejectedBurstLeaderFallsBackAcrossMonthBoundary() {
        var first = moment("first"), next = moment("next", 1)
        first.localDayKey = "2026-01-31"
        first.hasOwnMemory = true
        next.localDayKey = "2026-02-01"
        let bursts = ["first": "x", "next": "x"]
        let initial = AnnualAlbumSelection([next, first], bursts: bursts, calendar: calendar)
        XCTAssertEqual(initial.picks(month: 1), ["first"])
        XCTAssertEqual(initial.picks(month: 2), [])
        let checked = AnnualAlbumSelection([first, next], bursts: bursts,
                                           looks: ["first": CoverLook(isUtility: true)], calendar: calendar)
        XCTAssertEqual(checked.picks(month: 1), [])
        XCTAssertEqual(checked.picks(month: 2), ["next"])
    }

    func testDocumentsAndScreenshotsNeverReturnEvenInAnEmptyMonth() {
        var photos = ["screen", "receipt", "board", "text"].map { moment($0) }
        photos[0].isScreenshot = true
        photos[1].hasOwnMemory = true
        let looks = ["receipt": CoverLook(isUtility: true), "board": CoverLook(documentConfidence: 0.8),
                     "text": CoverLook(textArea: 0.2, textLineCount: 10)]
        XCTAssertTrue(AnnualAlbumSelection(photos, looks: looks, calendar: calendar).picks(month: 1).isEmpty)
    }

    func testBlurRejectsMarkedPhotosButPreservesUnknownAndSharpFaces() {
        var photos = ["blur", "portrait", "unknown"].map { moment($0) }
        photos[0].isChapterCover = true
        let stacks = [StackPhoto(id: "blur", captureDate: nil, quality: StackQuality(sharpness: 5))]
        let looks = ["portrait": CoverLook(sharpness: 20, faceCount: 1, faceQuality: 0.7)]
        XCTAssertEqual(AnnualAlbumSelection(photos, stacks: stacks, looks: looks, calendar: calendar).picks(month: 1),
                       ["portrait", "unknown"])
    }

    func testPersonalPriorityThenCoverScore() {
        let ids = ["memory", "heart", "together", "cover", "beautiful", "plain"]
        var photos = ids.enumerated().map { moment($1, $0) }
        photos[0].hasPartnerMemory = true
        photos[1].isPartnerFavorite = true
        photos[2].personIDs = ["a", "b"]
        photos[3].isChapterCover = true
        let looks = ["beautiful": CoverLook(aesthetics: 1), "cover": CoverLook(aesthetics: -1)]
        let result = AnnualAlbumSelection(photos.reversed(), looks: looks, couple: couple, calendar: calendar)
        for n in 1...5 { XCTAssertEqual(result.picks(month: 1, limit: n), Array(ids.prefix(n))) }
    }

    func testSpreadDeterministicAcrossInputOrdersAndLocalDays() {
        var photos = (1...31).map { moment(String($0)) }
        for i in photos.indices { photos[i].localDayKey = String(format: "2026-03-%02d", i + 1) }
        for order in [photos, Array(photos.reversed())] {
            let result = AnnualAlbumSelection(order, calendar: calendar)
            XCTAssertEqual(result.picks(month: 3, limit: 3), ["1", "16", "31"])
            XCTAssertEqual(result.picks(month: 3, limit: 0), [])
        }
    }

    func testTwentyThousandPhotoYear() {
        var photos = [RecapMomentInput](), stacks = [StackPhoto]()
        for i in 0..<20_000 {
            let photo = moment(String(i), (i / 2) * 3_150 + i % 2)
            photos.append(photo)
            stacks.append(StackPhoto(id: photo.id, captureDate: photo.captureDate, perceptualHash: UInt64(i / 2),
                                     quality: StackQuality(sharpness: Double(100 + i % 200))))
        }
        let start = ContinuousClock.now
        let result = AnnualAlbumSelection(photos, stacks: stacks, calendar: calendar)
        let picks = (1...12).flatMap { result.picks(month: $0) }
        print("20k annual selection including stacks and monthly picks: \(start.duration(to: .now))")
        XCTAssertEqual(result.survivors.count, 10_000)
        XCTAssertEqual(Set(picks).count, 60)
    }
}
