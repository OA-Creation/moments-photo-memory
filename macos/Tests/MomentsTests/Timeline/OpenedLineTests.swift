import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A line about a chapter or a day whose field was open while the same line
/// changed on another device or in another window.
@MainActor
final class OpenedLineTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    /// Held for the whole test: a ModelContext whose container is released crashes.
    private var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeLine(
        scope: NoteMemoryScope = .trip, author: String = MomentsAccount.localID, source: String? = nil
    ) throws -> (line: CollectionMemory, context: ModelContext) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        let line = CollectionMemory(
            scope: scope, scopeKey: scope == .trip ? "synthetic-trip" : "2001-02-03", text: "First words",
            authorAccountID: author, createdAt: base, sourceNoteID: source
        )
        context.insert(line)
        try context.save()
        return (line, context)
    }

    private func changeElsewhere(_ line: CollectionMemory, to text: String = "Words from elsewhere") {
        line.text = text
        line.updatedAt = base.addingTimeInterval(60)
    }

    func testNothingTypedLeavesNewerWordsAlone() throws {
        let (line, context) = try makeLine()
        let opened = OpenedLine(line, chapterID: "synthetic-trip")
        changeElsewhere(line)

        XCTAssertEqual(opened.write("First words", loaded: nil, in: context), .nothing)
        XCTAssertEqual(line.text, "Words from elsewhere")
        XCTAssertEqual(line.updatedAt, base.addingTimeInterval(60), "No edit to send")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MemoryRevision>()), 0)
    }

    func testTypedWordsKeepTheWordsFromElsewhereAsAnEarlierVersion() throws {
        let (line, context) = try makeLine()
        let opened = OpenedLine(line, chapterID: "synthetic-trip")
        changeElsewhere(line)

        XCTAssertEqual(opened.write(" Typed here ", loaded: nil, in: context, now: base.addingTimeInterval(120)), .words)
        XCTAssertEqual(line.text, "Typed here")
        XCTAssertEqual(line.updatedAt, base.addingTimeInterval(120))
        XCTAssertNil(line.sourceNoteID, "A chapter's line still needs to name no source")
        let kept = try XCTUnwrap(ConflictRevisionStore.conflictRevisions(forRecordID: line.id, in: context).first)
        XCTAssertEqual(kept.text, "Words from elsewhere")
        XCTAssertEqual(kept.editedAt, base.addingTimeInterval(60))
        XCTAssertEqual(kept.reason, "conflict:CollectionMemory:")
        try context.save()
    }

    func testAnUndisturbedEditMakesNoVersion() throws {
        let (line, context) = try makeLine()
        XCTAssertEqual(OpenedLine(line, chapterID: "synthetic-trip").write("Typed here", loaded: nil, in: context), .words)
        XCTAssertEqual(line.text, "Typed here")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MemoryRevision>()), 0)
    }

    /// Who may read a day's line follows its sources: the typed words wait for
    /// those of the text they were typed over and of the one they replace.
    func testTheTypedWordsOfADayNameBothSources() throws {
        let (line, context) = try makeLine(scope: .day, source: SourceNotes.chapters(["one"]))
        let opened = OpenedLine(line, chapterID: "one")
        changeElsewhere(line)
        line.sourceNoteID = SourceNotes.chapters(["two"])

        XCTAssertEqual(opened.write("Typed here", loaded: nil, in: context), .words)
        XCTAssertEqual(Set(SourceNotes.trips(line.sourceNoteID)), ["one", "two"])
    }

    func testEmptyingDeletesOnlyTheWordsTheFieldShowed() throws {
        let (line, context) = try makeLine()
        let opened = OpenedLine(line, chapterID: "synthetic-trip")
        XCTAssertEqual(opened.write(" ", loaded: nil, in: context), .emptied(line))
        XCTAssertEqual(line.text, "First words", "The page deletes it, with an undo")
        changeElsewhere(line)
        XCTAssertEqual(opened.write(" ", loaded: nil, in: context), .nothing)
        XCTAssertEqual(line.text, "Words from elsewhere")
    }

    func testWordsTypedOverADeletedLineBecomeANewOne() throws {
        let (line, context) = try makeLine(scope: .day, source: SourceNotes.chapters(["one"]))
        let opened = OpenedLine(line, chapterID: "one")
        context.delete(line)
        try context.save()

        XCTAssertEqual(opened.write("First words", loaded: nil, in: context), .nothing, "Deleted, and nothing typed")
        XCTAssertEqual(opened.write("Typed here", loaded: nil, in: context), .words)
        let new = try XCTUnwrap(context.fetch(FetchDescriptor<CollectionMemory>()).first)
        XCTAssertEqual(new.text, "Typed here")
        XCTAssertNotEqual(new.id, opened.id)
        XCTAssertEqual(new.scopeKey, "2001-02-03")
        XCTAssertEqual(SourceNotes.trips(new.sourceNoteID), ["one"])
    }

    func testThePartnersLineIsNeverWritten() throws {
        let (line, context) = try makeLine(author: "synthetic-partner")
        XCTAssertEqual(OpenedLine(line, chapterID: "synthetic-trip").write("Typed here", loaded: nil, in: context), .nothing)
        XCTAssertEqual(line.text, "First words")
    }
}
