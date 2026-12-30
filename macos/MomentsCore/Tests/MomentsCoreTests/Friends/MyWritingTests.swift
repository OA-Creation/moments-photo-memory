import Foundation
import XCTest
@testable import MomentsCore

@MainActor
final class MyWritingTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("MyWriting-\(UUID().uuidString)", isDirectory: true)
    private var library: URL { base.appendingPathComponent("Moments", isDirectory: true) }
    private var root: URL { MyWriting.root(besideLibrary: library) }
    private let chapter = MyWriting.Place(chapterID: "chapter-1")
    private let underPhoto = MyWriting.Place(chapterID: "chapter-1", photoID: "photo-1")

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func open(_ account: String = "account-A", disk: MyWritingDisk = .live) -> MyWriting {
        MyWriting(root: root, accountID: account, disk: disk)
    }

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func file(_ id: String, account: String = "account-A") -> URL {
        SyncStateStore.accountFolder(root: root, accountID: account).appendingPathComponent(id + ".json")
    }

    private func refusing(_ code: CocoaError.Code, reading: Bool = false, writing: Bool = false) -> MyWritingDisk {
        var disk = MyWritingDisk.live
        if reading { disk.read = { _ in throw CocoaError(code) } }
        if writing { disk.write = { _, _ in throw CocoaError(code) } }
        return disk
    }

    private func assert(_ trouble: MyWriting.Trouble, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? MyWriting.Trouble, trouble, line: line) }
    }

    func testADraftOutlivesTheApp() async throws {
        try open().keepDraft("Wir sind da", id: "a", place: underPhoto, now: date(1))
        try open().keepDraft("Wir sind da!  ", id: "a", place: underPhoto, now: date(2))

        let entry = try XCTUnwrap(open().contents().entries.first)
        XCTAssertEqual(entry.draft, MyWriting.Draft(text: "Wir sind da!  ", place: underPhoto, writtenAt: date(2)))
        XCTAssertEqual(entry.submissions, [])
    }

    func testNothingWrittenYetIsEmptyAndMakesNoFolder() async throws {
        XCTAssertEqual(try open().contents(), MyWriting.Contents(entries: [], damagedFiles: 0))
        try open().keepDraft(" \n", id: "a", place: chapter)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
    }

    func testAnEmptiedBoxNeverTakesTheWordsButLettingGoDoes() async throws {
        let writing = open()
        try writing.keepSubmission("added", submissionID: "s1", id: "a", place: chapter, now: date(1))
        try writing.keepDraft("a change", id: "a", place: chapter, now: date(2))
        try writing.keepDraft("", id: "a", place: chapter, now: date(3))
        XCTAssertEqual(try writing.contents().entries.first?.draft?.text, "a change")

        try writing.discardDraft(id: "a")
        XCTAssertNil(try writing.contents().entries.first?.draft)
        XCTAssertEqual(try writing.contents().entries.first?.submissions.map(\.text), ["added"])
    }

    func testEveryWordingIsKeptAndWhatWasTypedMeanwhileStays() async throws {
        let writing = open()
        try writing.keepDraft("one", id: "a", place: chapter, now: date(1))
        try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter, now: date(2))
        XCTAssertNil(try writing.contents().entries.first?.draft)

        try writing.keepDraft("two, still typing", id: "a", place: chapter, now: date(3))
        try writing.keepSubmission("two", submissionID: "s2", id: "a", place: chapter, now: date(4))
        let entry = try XCTUnwrap(open().contents().entries.first)
        XCTAssertEqual(entry.submissions.map(\.text), ["one", "two"])
        XCTAssertEqual(entry.submissions.map(\.outcome), [.notKnown, .notKnown])
        XCTAssertEqual(entry.draft?.text, "two, still typing")
    }

    func testASubmissionIsKeptOnceAndItsIDNeverMeansOtherWords() async throws {
        let writing = open()
        try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter, now: date(1))
        try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter, now: date(9))
        assert(.submissionIDTaken) { try writing.keepSubmission("two", submissionID: "s1", id: "a", place: chapter) }
        assert(.submissionIDTaken) { try writing.keepSubmission("one", submissionID: "s1", id: "a", place: underPhoto) }
        assert(.blank) { try writing.keepSubmission(" ", submissionID: "s2", id: "a", place: chapter) }
        XCTAssertEqual(try writing.contents().entries.first?.submissions.map(\.writtenAt), [date(1)])
    }

    func testTheFirstKnownOutcomeStands() async throws {
        let writing = open()
        try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter)
        try writing.settle(submissionID: "s1", id: "a", wasAdded: true)
        try writing.settle(submissionID: "s1", id: "a", wasAdded: false)
        XCTAssertEqual(try writing.contents().entries.first?.submissions.first?.outcome, .added)

        assert(.notReadable) { try writing.settle(submissionID: "s9", id: "a", wasAdded: true) }
        assert(.notReadable) { try writing.settle(submissionID: "s1", id: "gone", wasAdded: true) }
        XCTAssertEqual(try writing.contents().entries.map(\.id), ["a"])
    }

    func testAnotherAttemptAfterARefusalIsItsOwnSubmission() async throws {
        let writing = open()
        try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter, now: date(1))
        try writing.settle(submissionID: "s1", id: "a", wasAdded: false)
        assert(.submissionIDTaken) { try writing.keepSubmission("one", submissionID: "s1", id: "a", place: chapter) }

        // Stopped before the answer: not known, and never "not added".
        try writing.keepSubmission("one", submissionID: "s2", id: "a", place: chapter, now: date(2))
        XCTAssertEqual(try open().contents().entries.first?.submissions.map(\.outcome), [.notAdded, .notKnown])
        try open().settle(submissionID: "s2", id: "a", wasAdded: true)
        XCTAssertEqual(try open().contents().entries.first?.submissions.map(\.outcome), [.notAdded, .added])
    }

    func testASubmissionIsWrittenAgainAfterAWriteThatFailedLate() async throws {
        var late = MyWritingDisk.live
        late.write = { data, file in
            try MyWritingDisk.live.write(data, file)
            throw CocoaError(.fileWriteUnknown)
        }
        for _ in 1...2 {
            assert(.other) { try open(disk: late).keepSubmission("one", submissionID: "s1", id: "a", place: chapter) }
        }
        try open().keepSubmission("one", submissionID: "s1", id: "a", place: chapter)
        XCTAssertEqual(try open().contents().entries.first?.submissions.count, 1)
    }

    func testADraftLetGoLeavesNothingAndOddIDsAreRefused() async throws {
        let writing = open()
        try writing.keepDraft("never mind", id: "a", place: chapter)
        try writing.discardDraft(id: "a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("a").path))
        for id in ["", "a/b", "../a", "a.b"] {
            assert(.other) { try writing.keepDraft("words", id: id, place: chapter) }
        }
        XCTAssertEqual(try writing.contents().entries, [])
    }

    // MARK: - Full disk, locked phone, damaged file

    func testAFullDiskRefusesTheSubmissionAndKeepsWhatWasThere() async throws {
        try open().keepDraft("before", id: "a", place: chapter, now: date(1))
        let full = open(disk: refusing(.fileWriteOutOfSpace, writing: true))
        assert(.diskFull) { try full.keepSubmission("before", submissionID: "s1", id: "a", place: chapter) }
        assert(.diskFull) { try full.keepDraft("before and more", id: "a", place: chapter) }

        let entry = try XCTUnwrap(open().contents().entries.first)
        XCTAssertEqual(entry.draft?.text, "before")
        XCTAssertEqual(entry.submissions, [])
    }

    func testALockedPhoneIsNeitherEmptyNorDamagedAndNothingIsReplaced() async throws {
        try open().keepDraft("before", id: "a", place: chapter, now: date(1))
        let before = try Data(contentsOf: file("a"))
        let locked = open(disk: refusing(.fileReadNoPermission, reading: true))
        assert(.locked) { _ = try locked.contents() }
        assert(.locked) { _ = try locked.exportText(ids: ["a"]) { _ in "" } }
        assert(.locked) { try locked.keepDraft("after", id: "a", place: chapter) }
        assert(.locked) { try locked.keepSubmission("after", submissionID: "s1", id: "a", place: chapter) }
        XCTAssertEqual(try Data(contentsOf: file("a")), before)

        // Unlocked again: the same handle works on.
        let unlocked = open(disk: refusing(.fileWriteNoPermission, writing: true))
        assert(.locked) { try unlocked.keepDraft("new", id: "b", place: chapter) }
        XCTAssertEqual(try unlocked.contents().entries.map(\.id), ["a"])
    }

    func testADamagedFileIsCountedTakesNoOtherAndKeepsItsBytes() async throws {
        let writing = open()
        try writing.keepDraft("fine", id: "a", place: chapter)
        try writing.keepDraft("lost", id: "b", place: chapter)
        let broken = Data("{\"id\":\"b\",\"dra".utf8)
        try broken.write(to: file("b"))

        XCTAssertEqual(try writing.contents().entries.map(\.id), ["a"])
        XCTAssertEqual(try writing.contents().damagedFiles, 1)
        assert(.notReadable) { try writing.discardDraft(id: "b") }
        assert(.notReadable) { _ = try writing.exportText(ids: ["a", "b"]) { _ in "" } }
        XCTAssertEqual(try Data(contentsOf: file("b")), broken)

        // Typing on in the same place is saved, beside the damaged bytes.
        try writing.keepDraft("written again", id: "b", place: chapter)
        XCTAssertEqual(Set(try writing.contents().entries.compactMap(\.draft?.text)), ["fine", "written again"])
        XCTAssertEqual(try writing.contents().damagedFiles, 1)
        let files = try FileManager.default.contentsOfDirectory(at: file("b").deletingLastPathComponent(), includingPropertiesForKeys: nil)
        let aside = try XCTUnwrap(files.first { $0.pathExtension == "damaged" })
        XCTAssertEqual(try Data(contentsOf: aside), broken)
    }

    func testAFileTheDiskCannotReadHidesNoOther() async throws {
        try open().keepDraft("fine", id: "a", place: chapter)
        try open().keepDraft("bad sector", id: "b", place: chapter)
        var disk = MyWritingDisk.live
        disk.read = { file in
            if file.lastPathComponent == "b.json" { throw CocoaError(.fileReadUnknown) }
            return try MyWritingDisk.live.read(file)
        }
        let writing = open(disk: disk)
        XCTAssertEqual(try writing.contents().entries.map(\.id), ["a"])
        XCTAssertEqual(try writing.contents().damagedFiles, 1)
        XCTAssertEqual(try writing.exportText(ids: ["a"]) { _ in "day" }, "day\nfine\n")
        assert(.other) { try writing.keepDraft("again", id: "b", place: chapter) }
        XCTAssertEqual(try open().contents().entries.count, 2)
    }

    func testTheSystemsOwnErrorsAreTold() async {
        func wrapped(_ code: POSIXErrorCode) -> NSError {
            let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue))
            return NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileWriteUnknown.rawValue, userInfo: [NSUnderlyingErrorKey: cause])
        }
        XCTAssertEqual(MyWriting.trouble(wrapped(.ENOSPC)), .diskFull)
        XCTAssertEqual(MyWriting.trouble(wrapped(.EDQUOT)), .diskFull)
        XCTAssertEqual(MyWriting.trouble(wrapped(.EPERM)), .locked)
        XCTAssertEqual(MyWriting.trouble(wrapped(.EIO)), .other)
    }

    // MARK: - Accounts and the library

    func testSignOutClosesAndTheSameAccountFindsItsWordsAgain() async throws {
        let writing = open()
        try writing.keepSubmission("mine", submissionID: "s1", id: "a", place: chapter, now: date(1))
        writing.close()
        assert(.closed) { _ = try writing.contents() }
        assert(.closed) { _ = try writing.exportText(ids: ["a"]) { _ in "" } }
        assert(.closed) { try writing.keepSubmission("x", submissionID: "s2", id: "a", place: chapter) }

        // A save on its way when the next account opens stays with its writer.
        let other = open("account-B")
        try writing.keepDraft("typed last", id: "a", place: chapter, now: date(2))
        XCTAssertEqual(try other.contents().entries, [])
        let entry = try XCTUnwrap(open().contents().entries.first)
        XCTAssertEqual(entry.submissions.map(\.text), ["mine"])
        XCTAssertEqual(entry.draft?.text, "typed last")
    }

    func testTheFolderIsBesideTheLibraryAndNamesNoAccount() async throws {
        try open("_secret_person").keepDraft("mine", id: "a", place: chapter)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path))
        XCTAssertEqual(root.deletingLastPathComponent().path, library.deletingLastPathComponent().path)
        let names = try FileManager.default.subpathsOfDirectory(atPath: base.path)
        XCTAssertFalse(names.contains { $0.contains("secret") })
        // A preview build's library has its own name, and so do its words.
        XCTAssertNotEqual(MyWriting.root(besideLibrary: base.appendingPathComponent("Moments People Preview")), root)
    }

    // MARK: - Export

    func testTheExportHoldsOnlyTheChosenOwnWordsOldestFirst() async throws {
        let writing = open()
        try writing.keepSubmission("second", submissionID: "s1", id: "a", place: underPhoto, now: date(2))
        try writing.keepSubmission("second, changed", submissionID: "s2", id: "a", place: underPhoto, now: date(4))
        try writing.keepSubmission("second", submissionID: "s3", id: "a", place: underPhoto, now: date(5))
        try writing.keepDraft("first", id: "b", place: chapter, now: date(1))
        try writing.keepDraft("not chosen", id: "c", place: chapter, now: date(3))

        let text = try writing.exportText(ids: ["a", "b"]) { "day \(Int($0.timeIntervalSince1970))" }
        XCTAssertEqual(text, "day 1\nfirst\n\nday 2\nsecond\n\nday 4\nsecond, changed\n")
    }
}
