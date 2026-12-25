import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What an editor may do with the library while its box is empty for a
/// moment, and that its entry goes when the box does.
@MainActor
final class WritingBoxTests: XCTestCase {
    private var container: ModelContainer!
    private var memory: Memory!
    private var list: UnfinishedWords!
    private let key = SyncRecordKey(.memory, "words")

    override func setUp() async throws {
        container = try MomentsPersistence.makeContainer(inMemory: true)
        memory = Memory(id: "words", text: "before", authorAccountID: MomentsAccount.localID, mediaID: "photo")
        container.mainContext.insert(memory)
        try container.mainContext.save()
        list = UnfinishedWords()
    }

    override func tearDown() async throws {
        memory = nil
        container = nil
    }

    private var stored: LibraryMemorySnapshot { LibraryMemorySnapshot(memory: memory) }

    /// A pause with words in the box, as both editors save it.
    private func pause(with text: String, in box: WritingBox) {
        box.typed(stored: memory.text)
        box.willSave([key])
        memory.text = text
        memory.revision += 1
    }

    func testAnEmptiedMemoryGetsItsEarlierWordsBack() {
        let box = WritingBox(list: list)
        pause(with: "befo", in: box)
        box.typed(stored: memory.text)
        let baseline = stored
        XCTAssertEqual(box.pausedEmpty(memory, baseline: baseline), .putBack)
        XCTAssertEqual(memory.text, "before")
        XCTAssertGreaterThan(memory.revision, baseline.revision)
        XCTAssertTrue(list.holds(key))
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .keep, "already there")
        box.left()
        XCTAssertFalse(list.holds(key))
    }

    func testAMemoryBegunInThisSittingGoes() {
        let box = WritingBox(list: list)
        box.typed(stored: nil)
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .remove)
        XCTAssertEqual(box.pausedEmpty(nil, baseline: nil), .keep)
    }

    /// Its words went out meanwhile, after ten minutes without a key: then
    /// others may have them, and only leaving the box deletes them.
    func testWordsThatWentOutMeanwhileAreTheEarlierOnes() {
        let box = WritingBox(list: list)
        box.typed(stored: nil)
        list.leaveAll()
        box.typed(stored: memory.text)
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .keep)
        XCTAssertEqual(memory.text, "before")
    }

    func testAVersionFromElsewhereIsNotTouched() {
        let box = WritingBox(list: list)
        pause(with: "befo", in: box)
        let baseline = stored
        memory.text = "from the other window"
        XCTAssertEqual(box.pausedEmpty(memory, baseline: baseline), .keep)
        XCTAssertEqual(memory.text, "from the other window")
        XCTAssertFalse(WritingBox.isUnchanged(memory, since: baseline), "nor deleted when the box is left")
    }

    /// Words from another device that this box wrote over are the ones others
    /// have, also when there was no memory when typing began.
    func testWordsThatCameWhileTypingAreTheEarlierOnes() {
        let box = WritingBox(list: list)
        box.typed(stored: nil)
        box.found("from the phone")
        memory.text = "from the ph"
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .putBack)
        XCTAssertEqual(memory.text, "from the phone")
        box.found(nil)
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .remove)
    }

    /// The person never saw words the box saved over, so an emptied box gives
    /// them back, also after its own words went out meanwhile.
    func testUnseenWordsComeBackUntilTheFieldShowsThem() {
        let box = WritingBox(list: list)
        pause(with: "befo", in: box)
        box.found("from the phone")
        memory.text = "befor"
        list.leaveAll()
        box.typed(stored: memory.text)
        XCTAssertEqual(box.pausedEmpty(memory, baseline: stored), .putBack)
        XCTAssertEqual(memory.text, "from the phone")
        box.found(memory.text, isShown: true)
        XCTAssertNil(box.unseenWords)
    }

    /// However a field goes away, its words must not wait for it.
    func testABoxThatIsGoneHoldsNothing() {
        var box: WritingBox? = WritingBox(list: list)
        box?.typed(stored: nil)
        box?.willSave([key])
        XCTAssertTrue(list.holds(key))
        box = nil
        XCTAssertFalse(list.holds(key))
    }
}
