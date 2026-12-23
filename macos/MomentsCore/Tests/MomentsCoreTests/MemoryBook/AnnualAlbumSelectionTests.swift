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

    /// `days`: one photo per entry, best first, all in June.
    private func june(_ days: [Int], chapters: [String?] = []) -> AnnualAlbumSelection {
        var photos: [RecapMomentInput] = [], looks: [String: CoverLook] = [:]
        for (i, day) in days.enumerated() {
            var photo = moment("p\(i)", i)
            photo.localDayKey = String(format: "2026-06-%02d", day)
            photo.chapterID = chapters.indices.contains(i) ? chapters[i] : nil
            looks[photo.id] = CoverLook(aesthetics: 0.9 - Double(i) * 0.05)
            photos.append(photo)
        }
        return AnnualAlbumSelection(photos.reversed(), looks: looks, calendar: calendar)
    }

    private func numbers(_ ids: [String]) -> [Int] { ids.compactMap { Int($0.dropFirst()) }.sorted() }

    func testOneDayGivesTwoPhotosBeforeOtherDaysAreAsked() {
        let result = june([14, 14, 14, 14, 15, 21, 28])
        XCTAssertEqual(numbers(result.picks(month: 6)), [0, 1, 4, 5, 6])
        XCTAssertEqual(result.ranks["p0"], 0)
        XCTAssertEqual(result.ranks["p6"], 6)
        // Printed in the order of the days, whatever their rank.
        XCTAssertEqual(june([28, 14, 21]).picks(month: 6), ["p1", "p2", "p0"])
    }

    func testOneChapterGivesThreePhotosBeforeTheRestOfTheMonth() {
        let trip: [String?] = ["trip", "trip", "trip", "trip", "trip"]
        XCTAssertEqual(numbers(june([1, 2, 3, 4, 5, 20, 25], chapters: trip).picks(month: 6)), [0, 1, 2, 5, 6])
        // Photos outside any chapter are not one chapter together.
        for none in [nil, "", " "] as [String?] {
            let loose = june([1, 2, 3, 4, 5, 20], chapters: Array(repeating: none, count: 6))
            XCTAssertEqual(numbers(loose.picks(month: 6)), [0, 1, 2, 3, 4])
        }
    }

    func testPhotosSetAsideFillTheMonthBestFirst() {
        // Day 14 and the trip both run over: 2 and 3 wait for the day, 5 for the trip.
        let days = [14, 14, 14, 14, 15, 16, 28]
        let trip: [String?] = ["trip", "trip", "trip", nil, "trip", "trip", nil]
        let result = june(days, chapters: trip)
        XCTAssertEqual(numbers(result.picks(month: 6, limit: 4)), [0, 1, 4, 6])
        XCTAssertEqual(numbers(result.picks(month: 6, limit: 5)), [0, 1, 2, 4, 6])
        XCTAssertEqual(numbers(result.picks(month: 6, limit: 6)), [0, 1, 2, 3, 4, 6])
        XCTAssertEqual(numbers(result.picks(month: 6, limit: 99)), Array(0...6))
        XCTAssertEqual(numbers(june([9, 9, 9, 9, 9, 9]).picks(month: 6)), [0, 1, 2, 3, 4])
        // A higher limit only ever adds photos: the shortlist covers the picks.
        for limit in 1...7 {
            XCTAssertTrue(Set(result.picks(month: 6, limit: limit - 1)).isSubset(of: result.picks(month: 6, limit: limit)))
        }
    }

    func testHandPickedPhotosStayWhenTheAutomaticOnesSpread() {
        // Saved while 0...4 were automatic: 3 was taken out, 6 was added.
        let old: Set<String> = ["p0", "p1", "p2", "p3", "p4"]
        var edits = AnnualAlbumEdits()
        edits.set("p3", selected: false, automatic: old)
        edits.set("p6", selected: true, automatic: old)
        let now = Set(june([14, 14, 14, 14, 15, 21, 28]).picks(month: 6))
        XCTAssertEqual(numbers(Array(now.union(edits.added).subtracting(edits.removed))), [0, 1, 4, 5, 6])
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
