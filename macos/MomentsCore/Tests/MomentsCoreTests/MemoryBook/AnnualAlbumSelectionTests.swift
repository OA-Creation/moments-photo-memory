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

    func testOneReserveForDocumentsButNeverScreenshotsOrDeletedItems() {
        var photos = ["screen", "receipt", "board", "text"].map { moment($0) }
        photos[0].isScreenshot = true
        photos[1].hasOwnMemory = true
        let looks = ["receipt": CoverLook(isUtility: true), "board": CoverLook(documentConfidence: 0.8),
                     "text": CoverLook(textArea: 0.2, textLineCount: 10)]
        photos[0].hasOwnMemory = true
        photos.append(RecapMomentInput(id: "deleted", captureDate: .distantPast, isDeleted: true))
        let result = AnnualAlbumSelection(photos, looks: looks, calendar: calendar)
        XCTAssertEqual(result.picks(month: 1), ["receipt"])
        XCTAssertEqual(result.survivors, ["receipt"])
        photos.append(moment("clear"))
        XCTAssertEqual(AnnualAlbumSelection(photos, looks: looks, calendar: calendar).survivors, ["clear"])
    }

    func testBlurryAndDocumentMonthsSurviveBesideHealthyMonth() {
        var photos = ["soft", "best", "paper", "clear"].map { moment($0) }
        photos[2].localDayKey = "2026-02-09"
        photos[3].localDayKey = "2026-03-01"
        let looks = ["soft": CoverLook(sharpness: 2), "best": CoverLook(sharpness: 13),
                     "paper": CoverLook(isUtility: true)]
        let result = AnnualAlbumSelection(photos.reversed(), looks: looks, calendar: calendar)
        XCTAssertEqual(result.picks(month: 1), ["best"])
        XCTAssertEqual(result.picks(month: 2), ["paper"])
        XCTAssertEqual(result.picks(month: 3), ["clear"])
        XCTAssertEqual(result.automaticCover(recap: "paper", selected: ["best", "paper", "clear"]), "clear")
        XCTAssertEqual(result.automaticCover(recap: nil, selected: ["best", "clear"]), "clear")
        let reserves = AnnualAlbumSelection(Array(photos.prefix(3)), looks: looks, calendar: calendar)
        XCTAssertEqual(reserves.automaticCover(recap: "paper", selected: ["best", "paper"]), "paper")
        XCTAssertEqual(reserves.automaticCover(recap: nil, selected: ["best", "paper"]), "best")
        XCTAssertEqual(AnnualAlbumSelection(Array(photos.prefix(2)), looks: looks, calendar: calendar).survivors, ["best"])
    }

    func testInspectedShortlistBeatsUninspectedNeutralScoresAndSiblings() {
        let photos = (1...17).map { moment(String($0), $0) }
        let first = AnnualAlbumSelection(photos, calendar: calendar)
        let ids = first.picks(month: 1, limit: 12)
        let looks = Dictionary(uniqueKeysWithValues: ids.map { ($0, CoverLook(aesthetics: -0.1, sharpness: 200)) })
        let final = AnnualAlbumSelection(photos, bursts: ["1": "x", "13": "x"], looks: looks, calendar: calendar)
        XCTAssertEqual(final.picks(month: 1), ["1", "2", "3", "4", "5"])
        XCTAssertFalse(final.survivors.contains("13"))
    }

    func testRepliesDoNotOutrankScoreOrSpreadAndVideoMemoriesCount() {
        var a = moment("a"), b = moment("b"), c = moment("c")
        a.hasOwnMemory = true
        b.hasOwnMemory = true
        a.ownReplyCount = 1
        let looks = ["a": CoverLook(aesthetics: -1), "b": CoverLook(aesthetics: 1)]
        XCTAssertEqual(AnnualAlbumSelection([a, b], looks: looks, calendar: calendar).picks(month: 1, limit: 1), ["b"])
        b.isVideo = true
        XCTAssertEqual(AnnualAlbumSelection([b, c], calendar: calendar).picks(month: 1, limit: 1), ["b"])
        b.isVideo = false
        b.localDayKey = "2026-01-31"
        c.hasOwnMemory = true
        c.ownReplyCount = 1
        XCTAssertEqual(AnnualAlbumSelection([a, b, c], calendar: calendar).picks(month: 1, limit: 2), ["a", "b"])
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

    func testInspectsPromotedBurstReceiptAndCollectionAfterMonthlyPicks() async throws {
        var photos = (1...36).map { moment(String($0), $0) }
        // Six monthly picks across six months already occupy the collection head.
        for i in 0..<6 {
            photos[i].localDayKey = String(format: "2026-%02d-01", i + 1)
        }
        for i in 6..<photos.count { photos[i].localDayKey = "2026-07-01" }
        let collection = (1...6).map(String.init) + (24...36).map(String.init)
        var requests = [String]()
        let result = await AnnualAlbumSelection.inspected(
            photos, stacks: [], bursts: ["7": "x", "8": "x"], couple: couple, calendar: calendar,
            cover: "1", collections: [collection], monthLimit: 5, collectionLimit: 6
        ) { id in
            requests.append(id)
            return CoverLook(aesthetics: -0.1, isUtility: ["7", "8", "24"].contains(id))
        }
        let selected = try XCTUnwrap(result)
        XCTAssertTrue(requests.contains("8"))
        XCTAssertFalse(selected.survivors.contains("8"))
        let used = Set((1...12).flatMap { selected.picks(month: $0) })
        let extras = selected.collectionPicks(collection.filter { !used.contains($0) }, limit: 6)
        XCTAssertEqual(extras, (25...30).map(String.init))
        XCTAssertTrue(Set(extras).isSubset(of: Set(requests)))
        XCTAssertEqual(requests.count, Set(requests).count)
        XCTAssertLessThan(requests.count, photos.count)
    }

    func testOfflineMissesAreTriedOnceAndCancellationStopsThePass() async {
        let photos = (1...17).map { moment(String($0), $0) }
        var requests = [String]()
        let selection = await AnnualAlbumSelection.inspected(
            photos, stacks: [], bursts: [:], couple: couple, calendar: calendar,
            cover: "1", collections: [photos.map(\.id)], monthLimit: 5, collectionLimit: 6
        ) { id in
            requests.append(id)
            return nil
        }
        XCTAssertEqual(selection?.picks(month: 1), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(Set(requests).count, requests.count)
        let cancelled = await Task {
            var count = 0
            let selection = await AnnualAlbumSelection.inspected(
                photos, stacks: [], bursts: [:], couple: self.couple, calendar: self.calendar,
                cover: "1", collections: [], monthLimit: 5, collectionLimit: 6
            ) { _ in
                count += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return CoverLook()
            }
            return (selection == nil, count)
        }.value
        XCTAssertTrue(cancelled.0)
        XCTAssertEqual(cancelled.1, 1)
    }

    func testTwentyThousandPhotoYear() async throws {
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

        let sparse = stacks.map { StackPhoto(id: $0.id, captureDate: $0.captureDate, perceptualHash: $0.perceptualHash) }
        var count = 0
        let began = ContinuousClock.now
        let inspected = await AnnualAlbumSelection.inspected(
            photos, stacks: sparse, bursts: [:], couple: couple, calendar: calendar,
            cover: "0", collections: [Array(photos.suffix(100)).map(\.id)], monthLimit: 5, collectionLimit: 6
        ) { _ in
            count += 1
            return CoverLook(aesthetics: -0.1, sharpness: 200)
        }
        let checked = try XCTUnwrap(inspected)
        XCTAssertEqual((1...12).flatMap { checked.picks(month: $0) }.count, 60)
        print("20k annual selection with \(count) injected offline looks: \(began.duration(to: .now))")
        XCTAssertLessThanOrEqual(count, 12 * (CoverRanking.shortlistSize + 5) + 1 + 12)
    }
}
