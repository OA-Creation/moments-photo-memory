import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What the chapter judge reads of the words in the store. Synthetic library only.
@MainActor
final class ChapterJudgeWordsTests: XCTestCase {
    private let day = "2000-03-02"

    private func library() throws -> ModelContainer {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let context: ModelContext = container.mainContext
        let noon: Date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2000, month: 3, day: 2, hour: 12)))
        func photo(_ id: String, in trip: Trip, deleted: Bool = false) -> MediaItem {
            let item = MediaItem(id: id, captureDate: noon, localDayKey: day)
            context.insert(item)
            item.trip = trip
            if deleted { item.deletedAt = noon }
            return item
        }
        let trip = Trip(id: "a", name: "Synthetic a")
        let other = Trip(id: "b", name: "Synthetic b")
        context.insert(trip)
        context.insert(other)
        let mine = Memory(text: "Mine", authorAccountID: MomentsAccount.localID, mediaItem: photo("p1", in: trip))
        context.insert(mine)
        context.insert(Comment(memoryID: mine.id, text: "Their reply", authorAccountID: "partner"))
        context.insert(Memory(text: "Theirs", author: .partner, authorAccountID: "partner", mediaItem: photo("p2", in: trip)))
        let sealed = Memory(text: "SEALED", author: .partner, authorAccountID: "partner", mediaItem: photo("p3", in: trip))
        sealed.sealedUntilBothWritten = true
        context.insert(sealed)
        context.insert(Memory(text: "DELETED", authorAccountID: MomentsAccount.localID, mediaItem: photo("p4", in: trip, deleted: true)))
        context.insert(Memory(text: "OTHER", authorAccountID: MomentsAccount.localID, mediaItem: photo("p5", in: other)))
        context.insert(CollectionMemory(scope: .day, scopeKey: day, text: "Rain"))
        context.insert(CollectionMemory(scope: .day, scopeKey: "2000-03-09", text: "ANOTHER DAY"))
        context.insert(CollectionMemory(scope: .trip, scopeKey: "a", text: "Whole chapter"))
        try context.save()
        return container
    }

    private func texts(shared: Bool) throws -> [String] {
        let chapter = ChapterJudgeWords.Chapter(id: "a", isShared: shared, dayKeys: [day])
        return try ChapterJudgeWords.read([chapter], container: try library())["a"]?.texts.map(\.text) ?? []
    }

    func testASharedChapterGivesBothPeoplesWordsAndNothingSealedDeletedOrFromElsewhere() throws {
        XCTAssertEqual(try texts(shared: true), ["Whole chapter", "Rain", "Mine", "Their reply", "Theirs"])
    }

    func testAnyOtherChapterGivesOnlyThePersonsOwn() throws {
        XCTAssertEqual(try texts(shared: false), ["Whole chapter", "Rain", "Mine"])
    }

    func testTheBookKeepsADigestAndNoWords() throws {
        let chapter = ChapterJudgeWords.Chapter(id: "a", isShared: false, dayKeys: [day])
        let words: ChapterWords? = try ChapterJudgeWords.read([chapter], container: try library())["a"]
        let key: String = ChapterJudgeWords.key(words)
        XCTAssertEqual(key.count, 16)
        XCTAssertFalse(key.contains("Mine"))
        XCTAssertEqual(ChapterJudgeWords.key(nil), "")
        XCTAssertEqual(ChapterJudgeWords.key(ChapterWords()), "")
    }

    func testSharingIsUnknownOnlyUntilICloudHasSaidEverything() {
        func state(_ phase: SharingController.Phase, chosen: Set<String> = [], received: Set<String> = [], known: Bool = false, saved: Set<String> = [], receives: Bool = false) -> Bool? {
            ChapterJudgeWords.state("a", phase: phase, chosen: chosen, received: received, knowsReceived: known, savedIDs: saved, receivesShares: receives)
        }
        XCTAssertEqual(state(.shared(isOwner: true), chosen: ["a"]), true)
        XCTAssertEqual(state(.shared(isOwner: true), chosen: ["b"]), false)
        XCTAssertEqual(state(.shared(isOwner: false), received: ["a"]), true)
        XCTAssertEqual(state(.shared(isOwner: false), received: ["b"], known: true), false)
        XCTAssertNil(state(.shared(isOwner: false), received: ["b"]), "the share is read only partly")
        XCTAssertEqual(state(.shared(isOwner: false), known: true), false, "read to its end, and nothing is shared")
        for phase in [.checking, .signedOut, .unavailable] as [SharingController.Phase] {
            XCTAssertEqual(state(phase), false)
            XCTAssertNil(state(phase, saved: ["a"]))
            XCTAssertNil(state(phase, receives: true))
        }
        XCTAssertEqual(state(.notShared, receives: true), false)
    }
}
