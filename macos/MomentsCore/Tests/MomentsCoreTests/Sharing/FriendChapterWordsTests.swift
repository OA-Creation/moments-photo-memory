import Foundation
import XCTest
import MomentsCore

final class FriendChapterWordsTests: XCTestCase {
    typealias Offer = FriendChapterWords
    let photo = Offer.Photo(id: "p1", dayKey: "d1", isOwn: true, recentlyDeleted: false)
    let source = SourceNotes.chapters(["c1"])

    func row(_ id: String? = "m1", _ kind: Offer.Kind = .memory("p1"),
             _ edit: (inout Offer.Candidate) -> Void = { _ in }) -> Offer.Candidate {
        var value = Offer.Candidate(id: id, kind: kind)
        value.text = "#1"
        value.createdAt = Date(timeIntervalSince1970: 10)
        value.authorAccountID = "a1"
        if case .memory = kind { value.authorRaw = "me" }
        (value.isCurrent, value.isSealed) = (true, false)
        (value.state, value.writing) = (.clear, .personal)
        edit(&value)
        return value
    }

    func offer(_ rows: [Offer.Candidate], photos: [Offer.Photo]? = nil, starter: String = "a1") throws -> Offer {
        try XCTUnwrap(Offer(chapterID: "c1", starterID: starter, onlyCurrentAccount: .yes, photos: photos ?? [photo],
                              notePhotos: ["n1": "p1", "n9": "p9"], candidates: rows))
    }

    func reject(_ reason: Offer.Reason, _ kind: Offer.Kind = .memory("p1"), photos: [Offer.Photo]? = nil,
                line: UInt = #line, _ edit: (inout Offer.Candidate) -> Void = { _ in }) throws {
        let result = try offer([row("m1", kind, edit)], photos: photos)
        XCTAssertEqual(result.omissions.map(\.reason), [reason], line: line)
        XCTAssertTrue(result.photos.flatMap(\.words).isEmpty && result.chapter.isEmpty, line: line)
    }

    func testForeignAccountOverridesMe() throws { try reject(.notOwn) { $0.authorAccountID = "a2" } }
    func testEarlierVersion() throws { try reject(.earlierVersion) { $0.isCurrent = false } }
    func testBlank() throws { try reject(.blank) { $0.text = " \t\n\u{3000}" } }
    func testSealedEvenWhenReadable() throws { try reject(.sealed) { $0.isSealed = true } }
    func testLetterOrCapsule() throws { try reject(.privateText, .privateText) }
    func testUnknownKind() throws { try reject(.unknownKind, .unknown) }
    func testPendingDeletion() throws { try reject(.pendingDeletion) { $0.state = .pendingDeletion } }
    func testUnresolvedChange() throws { try reject(.unresolved) { $0.state = .unresolved } }
    func testUnread() throws { try reject(.unread) { $0.state = .unread } }
    func testUnrewrittenSuggestion() throws { try reject(.generated) { $0.writing = .generated } }
    func testUnchosenPhoto() throws { try reject(.photoNotChosen, .memory("p2")) }
    func testOtherPhotoOwner() throws {
        let partners = Offer.Photo(id: "p1", dayKey: "d1", isOwn: false, recentlyDeleted: false)
        try reject(.notOwnPhoto, photos: [partners])
        try reject(.dayNotChosen, .day("d1", sourceNoteID: source), photos: [partners])
        try reject(.unsafeSource, .chapter("c1", sourceNoteID: SourceNotes.kept(["n1"])), photos: [partners])
    }
    func testRecentlyDeleted() throws {
        let deleted = Offer.Photo(id: "p1", dayKey: "d1", isOwn: true, recentlyDeleted: true)
        try reject(.recentlyDeleted, photos: [deleted])
        try reject(.dayNotChosen, .day("d1", sourceNoteID: source), photos: [deleted])
        try reject(.unsafeSource, .chapter("c1", sourceNoteID: SourceNotes.kept(["n1"])), photos: [deleted])
    }
    func testOtherChapter() throws { try reject(.otherChapter, .chapter("c2", sourceNoteID: source)) }
    func testOtherDay() throws { try reject(.dayNotChosen, .day("d2", sourceNoteID: source)) }
    func testMissingMemory() throws { try reject(.context, .comment(memoryID: "m2", parentID: nil)) }

    func testMissingEvidence() throws {
        XCTAssertEqual(try offer([row(nil)]).omissions.map(\.reason), [.incomplete])
        try reject(.incomplete) { $0.createdAt = nil }
        try reject(.incomplete) { $0.text = nil }
        try reject(.incomplete) { $0.isSealed = nil }
        try reject(.incomplete) { $0.isCurrent = nil }
        try reject(.incomplete, .memory(nil))
        try reject(.unread) { $0.state = nil }
        try reject(.incomplete) { $0.writing = nil }
        try reject(.incomplete, photos: [.init(id: "p1", dayKey: "d1", isOwn: nil, recentlyDeleted: false)])
        try reject(.incomplete, photos: [.init(id: "p1", dayKey: "d1", isOwn: true, recentlyDeleted: nil)])
    }

    func testUndoableNoteStillHasAIMark() throws {
        try reject(.generated, .chapter("c1", sourceNoteID: "n1"))
        try reject(.generated, .day("d1", sourceNoteID: "n1"))
    }

    /// Undo on a device without the note's record leaves the AI's line and only takes its mark.
    func testLineAnUndoCouldNotTakeBack() throws {
        for origin in [SourceNotes.kept(["n1"]), SourceNotes.adding(["n1"], to: source)] {
            for kind in [Offer.Kind.chapter("c1", sourceNoteID: origin), .day("d1", sourceNoteID: origin)] {
                try reject(.generated, kind) { $0.writing = .generated }
                try reject(.incomplete, kind) { $0.writing = nil }
            }
        }
        let typed = row("c", .chapter("c1", sourceNoteID: source)) { $0.writing = nil }
        XCTAssertEqual(try offer([typed]).chapter.map(\.id), ["c"])
    }

    func testSourceOfAnotherOrUnknownPlace() throws {
        let other = SourceNotes.chapters(["c2"])
        let unsafe: [String?] = ["", SourceNotes.unknown, other, SourceNotes.chapters(["c1", "c2"]),
            SourceNotes.kept(["n2"]), SourceNotes.kept(["n9"]), SourceNotes.adding(["n9"], to: source),
            SourceNotes.moved(source, from: "c1", to: nil), SourceNotes.moved(source, from: "c1", to: "c2")]
        for origin in unsafe {
            try reject(origin == "" ? .generated : .unsafeSource, .day("d1", sourceNoteID: origin))
            try reject(origin == "" ? .generated : .unsafeSource, .chapter("c1", sourceNoteID: origin))
        }
        try reject(.unsafeSource, .day("d1", sourceNoteID: nil))
    }

    func testSourceInThisChapterOrOnAChosenPhoto() throws {
        let merged = SourceNotes.moved(SourceNotes.chapters(["c2"]), from: "c2", to: "c1")
        for origin in [source, merged, SourceNotes.kept(["n1"]), SourceNotes.adding(["n1"], to: source)] {
            let rows = [row("c", .chapter("c1", sourceNoteID: origin)), row("d", .day("d1", sourceNoteID: origin))]
            XCTAssertEqual(try offer(rows).chapter.map(\.id), ["c", "d"], origin ?? "nil")
        }
        XCTAssertEqual(try offer([row("c", .chapter("c1", sourceNoteID: nil))]).chapter.map(\.id), ["c"])
    }

    func testLegacyRequiresRawMe() throws {
        for mark in [nil, "partner", "?", "ME", "me "] as [String?] {
            try reject(.notOwn) { $0.authorAccountID = nil; $0.authorRaw = mark }
        }
        let legacy = row { $0.authorAccountID = nil }
        XCTAssertEqual(try offer([legacy]).photos.first?.words.map(\.id), ["m1"])
        XCTAssertNotEqual(try offer([legacy]), try offer([legacy], starter: "a2"))
        try reject(.notOwn, .chapter("c1", sourceNoteID: source)) { $0.authorAccountID = nil; $0.authorRaw = "me" }
    }

    func testAccountSwitch() throws {
        let own = row { $0.authorRaw = "partner" }
        XCTAssertEqual(try offer([own]).photos.first?.words.map(\.id), ["m1"])
        XCTAssertEqual(try offer([own], starter: "a2").omissions.map(\.reason), [.notOwn])
    }

    func testLibraryAccountChanged() throws { try blocked(.no, .differentLibraryAccount) }
    func testLibraryHistoryUnknown() throws { try blocked(.unknown, .unknownLibraryHistory) }
    func blocked(_ history: Offer.AccountHistory, _ reason: Offer.Reason) throws {
        let rows = [row(), row("m2") { $0.authorAccountID = nil }, row("r", .comment(memoryID: "m1", parentID: nil)),
                    row("c", .chapter("c1", sourceNoteID: source)), row("d", .day("d1", sourceNoteID: source))]
        XCTAssertTrue(try offer(rows).omissions.isEmpty)
        let result = try XCTUnwrap(Offer(chapterID: "c1", starterID: "a1", onlyCurrentAccount: history,
                                            photos: [photo], notePhotos: [:], candidates: rows))
        XCTAssertTrue(result.photos.flatMap(\.words).isEmpty && result.chapter.isEmpty)
        XCTAssertEqual(result.omissions.map(\.id), rows.map(\.id))
        XCTAssertEqual(result.omissions.map(\.reason), Array(repeating: reason, count: rows.count))
    }

    func testMixedChapterAndOrder() throws {
        let second = Offer.Photo(id: "p2", dayKey: "d2", isOwn: true, recentlyDeleted: false)
        let excluded: [(Offer.Candidate, Offer.Reason)] = [
            (row("x1") { $0.isSealed = true }, .sealed), (row("x2") { $0.state = .unread }, .unread),
            (row("x3") { $0.authorAccountID = "a2" }, .notOwn), (row("x4", .privateText), .privateText),
            (row("x5", .comment(memoryID: "x3", parentID: nil)), .context),
            (row("x6", .memory("p3")), .photoNotChosen), (row("x7") { $0.text = "" }, .blank),
            (row("x8") { $0.isCurrent = false }, .earlierVersion), (row("x9", .unknown), .unknownKind),
            (row("x10", .day("d2", sourceNoteID: SourceNotes.unknown)), .unsafeSource),
            (row("x11") { $0.writing = .generated }, .generated),
            (row("x12") { $0.state = .pendingDeletion }, .pendingDeletion),
            (row("x13") { $0.state = .unresolved }, .unresolved),
        ]
        let rows = [row("r1", .comment(memoryID: "m1", parentID: "r2")),
                    row("d", .day("d1", sourceNoteID: source)), row("m2", .memory("p2")),
                    row("r2", .comment(memoryID: "m1", parentID: nil)) { $0.createdAt = .distantPast },
                    row("c", .chapter("c1", sourceNoteID: source)), row()]
        let result = try offer(rows + excluded.map { $0.0 }, photos: [second, photo])
        XCTAssertEqual(result.photos.map(\.photo.id), ["p2", "p1"])
        XCTAssertEqual(result.photos.map { $0.words.map(\.id) }, [["m2"], ["r2", "m1", "r1"]])
        XCTAssertEqual(result.chapter.map(\.id), ["c", "d"])
        XCTAssertEqual(result.omissions.map(\.id), excluded.map { $0.0.id })
        XCTAssertEqual(result.omissions.map(\.reason), excluded.map { $0.1 })
    }

    func testEqualTimesIgnoreInputOrder() throws {
        let rows = [row("m2"), row("m1")]
        XCTAssertEqual(try offer(rows), try offer(Array(rows.reversed())))
        XCTAssertEqual(try offer(rows).photos.first?.words.map(\.id), ["m1", "m2"])
        let left = [row("x1") { $0.authorAccountID = "a2" }, row("x2") { $0.isSealed = true }]
        XCTAssertEqual(try offer(rows), try offer(left + rows))
        XCTAssertEqual(try offer(left + rows), try offer(rows + left.reversed()))
    }

    func testEntireReplyChainMustBeOfferedOnSameMemory() throws {
        let reply = row("r1", .comment(memoryID: "m1", parentID: "r2"))
        let parent = row("r2", .comment(memoryID: "m1", parentID: nil))
        for root in [row { $0.authorAccountID = "a2" }, row { $0.isSealed = true }, row("m1", .memory("p2"))] {
            XCTAssertEqual(try offer([reply, parent, root]).omissions.prefix(2).map(\.reason), [.context, .context])
        }
        let foreign = row("r2", parent.kind) { $0.authorAccountID = "a2" }
        let cycle = row("r2", .comment(memoryID: "m1", parentID: "r1"))
        let other = row("r2", .comment(memoryID: "m2", parentID: nil))
        let contexts: [[Offer.Candidate]] = [[], [foreign], [cycle], [other, row("m2")], [row("r2")]]
        for context in contexts {
            XCTAssertEqual(try offer([reply, row()] + context).omissions.first?.reason, .context)
        }
    }

    func testAmbiguousIDs() throws {
        XCTAssertEqual(try offer([row(), row()]).omissions.map(\.reason), [.ambiguousID, .ambiguousID])
        try reject(.ambiguousID, photos: [photo, photo])
    }

    func testExactOfferAndRetry() throws {
        let long = "  " + String(repeating: "#", count: 20_000) + "\n"
        let original = row { $0.text = long }
        let result = try offer([original])
        XCTAssertEqual(result.photos.first?.words.first?.text, long)
        XCTAssertEqual(result, try offer([original]))
        XCTAssertNotEqual(result, try offer([row { $0.text = long + "!" }]))
        XCTAssertNotEqual(result, try offer([row("m2") { $0.text = long }]))
        XCTAssertNotEqual(try offer([row { $0.text = "\u{e9}" }]), try offer([row { $0.text = "e\u{301}" }]))
        XCTAssertNotEqual(try offer([]), try offer([], photos: []))
        let other = Offer.Photo(id: "p2", dayKey: "d1", isOwn: true, recentlyDeleted: false)
        XCTAssertNotEqual(try offer([], photos: [photo]), try offer([], photos: [other]))
    }

    func testEmptyIsNotFailedRead() throws {
        XCTAssertNil(Offer(chapterID: "c1", starterID: "a1", onlyCurrentAccount: .yes, photos: [], notePhotos: [:], candidates: nil))
        XCTAssertNil(Offer(chapterID: "c1", starterID: "", onlyCurrentAccount: .yes, photos: [], notePhotos: [:], candidates: []))
        let result = try offer([], photos: [])
        XCTAssertTrue(result.photos.isEmpty && result.chapter.isEmpty && result.omissions.isEmpty)
    }
}
