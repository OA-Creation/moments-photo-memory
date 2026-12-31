import XCTest
@testable import MomentsCore

extension FriendChapterWords {
    /// An offer from a made-up library.
    /// - Parameter texts: by the photo they stand under; "c" and "c-…" stand
    ///   at the beginning of the chapter. Each has the ID "w-…".
    /// - Parameter others: for bringing: the photos that are somebody else's.
    static func made(
        photos: [String], texts: [String: String], partners: Set<String> = [], sealed: Set<String> = [], unsettled: Set<String> = [], deleted: Set<String> = [],
        history: AccountHistory = .yes, others: Set<String>? = nil
    ) -> FriendChapterWords? {
        let rows = texts.keys.sorted().map { (id: String) -> Candidate in
            let isAboutAll = id == "c" || id.hasPrefix("c-")
            var row = Candidate(id: "w-\(id)", kind: isAboutAll ? .chapter("c", sourceNoteID: nil) : .memory(id))
            row.text = texts[id]
            row.createdAt = Date(timeIntervalSince1970: 1)
            row.authorAccountID = partners.contains(id) ? "partner" : "me"
            row.authorRaw = partners.contains(id) ? "partner" : "me"
            (row.isCurrent, row.isSealed, row.state, row.writing) = (true, sealed.contains(id), unsettled.contains(id) ? .unresolved : .clear, .personal)
            return row
        }
        return FriendChapterWords(
            chapterID: "c", starterID: "me", onlyCurrentAccount: history,
            photos: photos.map {
                .init(id: $0, dayKey: nil, isOwn: !(others ?? partners).contains($0), recentlyDeleted: deleted.contains($0))
            }, notePhotos: [:], candidates: rows, isBringing: others != nil
        )
    }
}

/// What the start page offers and ticks, and what fits into one round.
final class FriendStartChoiceTests: XCTestCase {
    private func choice(_ ids: [String], videos: Set<String> = [], _ offer: FriendChapterWords?) throws -> FriendStartChoice {
        var choice = FriendStartChoice(items: ids.map { .init(id: $0, isVideo: videos.contains($0)) })
        choice.show(try XCTUnwrap(offer))
        return choice
    }

    func testOnlyTheirOwnPhotosAndWordsAreOffered() throws {
        let ids = ["p1", "p2", "video", "partner", "gone"]
        let choice = try choice(ids, videos: ["video"], .made(
            photos: ids,
            texts: ["p1": "Mine", "p2": "Sealed", "video": "Under a video", "partner": "Not mine", "c": "All", "c-2": "Theirs", "c-3": "Just typed"],
            partners: ["partner", "c-2"], sealed: ["p2"], unsettled: ["c-3"], deleted: ["gone"]
        ))
        XCTAssertEqual(choice.photos, ["p1", "p2"])
        XCTAssertEqual(choice.chosenPhotos, ["p1", "p2"])
        XCTAssertEqual(choice.chosenWords.map(\.text), ["All", "Mine"])
        var expected = FriendStartOmissions()
        (expected.partnersPhotos, expected.partnersTexts, expected.sealedTexts) = (1, 2, 1)
        (expected.videos, expected.otherTexts, expected.otherPhotos, expected.syncingTexts) = (1, 1, 1, 1)
        XCTAssertEqual(choice.omissions, expected)
    }

    func testPrivateWordsAreNamedAndStayOut() throws {
        let choice = try choice(["p1"], FriendChapterWords(
            chapterID: "c", starterID: "me", onlyCurrentAccount: .yes, photos: [.init(id: "p1", dayKey: nil, isOwn: true, recentlyDeleted: false)],
            notePhotos: [:], candidates: [.init(id: "w", kind: .privateText)]
        ))
        XCTAssertEqual(choice.chosenWords, [])
        XCTAssertEqual(choice.omissions.privateTexts, 1)
    }

    func testALibraryThatOthersUsedTicksNothing() throws {
        let choice = try choice(["p1"], .made(photos: ["p1"], texts: ["p1": "Mine?"], history: .no))
        XCTAssertEqual(choice.photos, ["p1"])
        XCTAssertTrue(choice.isEmpty)
        XCTAssertEqual(choice.omissions.otherTexts, 1)
    }

    func testTheSameTextTwiceAtOnePlaceIsOne() throws {
        let choice = try choice(["p1"], .made(photos: ["p1"], texts: ["c": "Same", "c-2": "Same", "p1": "Same"]))
        XCTAssertEqual(choice.chosenWords.map(\.id), ["w-c", "w-p1"])
    }

    func testANewReadKeepsWhatWasTakenOut() throws {
        var choice = try choice(["p1", "p2"], .made(photos: ["p1", "p2"], texts: ["p1": "One", "p2": "Two"]))
        choice.toggle(photo: "p2")
        choice.toggle(word: "w-p1")
        choice.show(.made(photos: ["p1", "p2"], texts: ["p1": "One, better", "p2": "Two", "c": "New"]))
        XCTAssertEqual(choice.chosenPhotos, ["p1"])
        XCTAssertEqual(choice.chosenWords.map(\.text), ["New"], "Only words they never saw are ticked again")
    }

    func testARoundHoldsWhatOneRequestTakes() throws {
        let ids = (1...70).map { "p\($0)" }
        var choice = try choice(ids, .made(photos: ids, texts: ["p3": "Three"]))
        XCTAssertEqual(choice.next, Array(ids.prefix(60)))
        let sizes = ["p1": 15_000_000, "p2": 15_000_000, "p3": 15_000_000, "p4": 1]
        XCTAssertEqual(choice.round(of: ["p1", "p2", "p3", "p4"], sizes: sizes), .init(photos: ["p1", "p2"], words: [], bytes: 30_000_000))

        var room = FriendRoundRoom(bytes: 10, records: 3)
        XCTAssertFalse(room.take(bytes: 1, records: 4))
        XCTAssertFalse(room.take(bytes: 11, records: 1))
        XCTAssertTrue(room.take(bytes: 10, records: 3))
        XCTAssertFalse(room.take(bytes: 0, records: 1))
    }

    func testWhatCouldNotBeLoadedWaitsBehindTheOthers() throws {
        let ids = (1...70).map { "p\($0)" }
        var choice = try choice(ids, .made(photos: ids, texts: ["p1": "One"]))
        let bad = Set(ids.prefix(60))
        XCTAssertNil(choice.round(of: choice.next, sizes: [:]))
        XCTAssertEqual(choice.failed, bad)
        XCTAssertEqual(choice.next.prefix(10), ids.suffix(10))
        let round = try XCTUnwrap(choice.round(of: choice.next, sizes: Dictionary(uniqueKeysWithValues: choice.next.map { ($0, 1) })))
        XCTAssertEqual(round.photos.count, 60)
        XCTAssertEqual(round.words, ["w-p1"])
        XCTAssertEqual(choice.failed.count, 10)
        choice.landed(round)
        XCTAssertEqual(choice.chosenPhotos.count, 10)
        XCTAssertEqual(choice.chosenWords, [])
    }
}
