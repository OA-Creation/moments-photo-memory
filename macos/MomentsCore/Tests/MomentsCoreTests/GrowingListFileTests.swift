import XCTest
@testable import MomentsCore

final class GrowingListFileTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("GrowingListFileTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var listURL: URL { folder.appendingPathComponent("list.json") }
    private var changesURL: URL { GrowingListFile<[String], String>.changesURL(for: listURL) }

    /// The write guard in small: a set of names, and those not on disk yet.
    private final class Names {
        let file: GrowingListFile<[String], String>
        private(set) var all: Set<String>
        private(set) var unsaved: Set<String> = []

        init(_ url: URL, smallestRewrite: Int = 65_536) {
            file = GrowingListFile(listURL: url, smallestRewrite: smallestRewrite)
            let loaded = file.load()
            all = Set(loaded.list ?? []).union(loaded.changes)
        }

        func add(_ names: [String]) throws {
            for name in names where all.insert(name).inserted { unsaved.insert(name) }
            try file.save(
                take: { defer { unsaved = [] }; return unsaved.sorted() },
                putBack: { unsaved.formUnion($0) },
                whole: { all.sorted() }
            )
        }
    }

    private func name(_ index: Int) -> String {
        "00000000-0000-0000-0000-\(1_000_000_000_000 + index)/L0/001"
    }

    func testTwentyThousandPhotosWriteAFewTimesTheListNotOncePerPhoto() throws {
        let names = Names(listURL)
        var wholeEachTime = 0
        let rowSize = name(0).utf8.count + 5 // quotes, comma, two escaped slashes
        for start in stride(from: 0, to: 20_000, by: 10) {
            try names.add((start..<start + 10).map(name))
            // What one whole-file write per photo cost for the same ten.
            for count in start + 1...start + 10 { wholeEachTime += count * rowSize }
        }
        let listSize = 20_000 * rowSize
        print("20,000 names: \(names.file.bytesWritten) bytes; whole list each time: \(wholeEachTime) bytes; list: \(listSize)")
        XCTAssertLessThan(names.file.bytesWritten, listSize * 4)
        XCTAssertGreaterThan(wholeEachTime, listSize * 5_000)
        XCTAssertEqual(Names(listURL).all.count, 20_000)
    }

    func testEachSaveIsOnDiskWhenItReturns() throws {
        let names = Names(listURL, smallestRewrite: 200)
        for index in 0..<60 {
            try names.add([name(index)])
            XCTAssertEqual(Names(listURL, smallestRewrite: 200).all, names.all, "after \(index)")
        }
    }

    func testAnOldListIsReadAndKept() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(["old-1", "old-2"]).write(to: listURL)
        let before = try Data(contentsOf: listURL)
        let names = Names(listURL)
        XCTAssertEqual(names.all, ["old-1", "old-2"])
        try names.add(["new"])
        XCTAssertEqual(try Data(contentsOf: listURL), before)
        XCTAssertEqual(Names(listURL).all, ["old-1", "old-2", "new"])
    }

    func testALineCutShortLosesOnlyItself() throws {
        try Names(listURL).add(["a"])
        let whole = try Data(contentsOf: changesURL)
        try Names(listURL).add(["b"])
        let both = try Data(contentsOf: changesURL)
        // Stopped at every possible byte of the second save.
        for length in whole.count..<both.count {
            try both.prefix(length).write(to: changesURL)
            let names = Names(listURL)
            XCTAssertTrue(names.all.isSubset(of: ["a", "b"]) && names.all.contains("a"))
            try names.add(["c"])
            XCTAssertTrue(Names(listURL).all.isSuperset(of: ["a", "c"]), "cut at \(length)")
        }
    }

    func testStoppingBetweenTheNewListAndTheEmptiedChangesChangesNothing() throws {
        let names = Names(listURL)
        try names.add(["a", "b"])
        let changes = try Data(contentsOf: changesURL)
        try JSONEncoder().encode(["a", "b"]).write(to: listURL)
        XCTAssertEqual(try Data(contentsOf: changesURL), changes)
        XCTAssertEqual(Names(listURL).all, ["a", "b"])
    }

    func testWhatTheDiskRefusedIsWrittenByTheNextSave() throws {
        let names = Names(listURL)
        try names.add(["a"])
        // A folder in the file's place refuses every write.
        let aside = folder.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: changesURL, to: aside)
        try FileManager.default.createDirectory(at: changesURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try names.add(["b"]))
        XCTAssertEqual(names.unsaved, ["b"])
        try FileManager.default.removeItem(at: changesURL)
        try FileManager.default.moveItem(at: aside, to: changesURL)
        try names.add([])
        XCTAssertEqual(names.unsaved, [])
        XCTAssertEqual(Names(listURL).all, ["a", "b"])
    }

    func testProvingRoomLeavesTheRowsAlone() throws {
        let names = Names(listURL)
        try names.file.proveRoom()
        try names.add(["a"])
        let before = try Data(contentsOf: changesURL)
        try names.file.proveRoom()
        XCTAssertEqual(try Data(contentsOf: changesURL), before)
        try FileManager.default.removeItem(at: changesURL)
        try FileManager.default.createDirectory(at: changesURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try names.file.proveRoom())
    }

    func testAListThatCannotBeReadIsNeverReplaced() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let broken = Data("[\"old-1\", \"ol".utf8)
        try broken.write(to: listURL)
        let names = Names(listURL, smallestRewrite: 10)
        for index in 0..<20 { try names.add([name(index)]) }
        XCTAssertEqual(try Data(contentsOf: listURL), broken)
        XCTAssertEqual(Names(listURL, smallestRewrite: 10).all.count, 20)
    }

    func testAFailedRewriteKeepsTheRows() throws {
        let names = Names(listURL, smallestRewrite: 10)
        // A folder where the new list would be prepared makes every rewrite fail.
        try FileManager.default.createDirectory(
            at: listURL.appendingPathExtension("new").appendingPathComponent("x"), withIntermediateDirectories: true
        )
        try names.add(["a-name-long-enough"])
        try names.add(["b"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: listURL.path))
        XCTAssertEqual(Names(listURL, smallestRewrite: 10).all, ["a-name-long-enough", "b"])
    }

    func testManyAtOnceAreAllOnDisk() throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var all: Set<String> = []
            var unsaved: Set<String> = []
        }
        let file = GrowingListFile<[String], String>(listURL: listURL, smallestRewrite: 500)
        _ = file.load()
        let shared = Shared()
        let url = listURL
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let mine = "name-\(index)"
            shared.lock.withLock { _ = shared.all.insert(mine); _ = shared.unsaved.insert(mine) }
            try? file.save(
                take: { shared.lock.withLock { defer { shared.unsaved = [] }; return shared.unsaved.sorted() } },
                putBack: { rows in shared.lock.withLock { shared.unsaved.formUnion(rows) } },
                whole: { shared.lock.withLock { shared.all.sorted() } }
            )
        }
        XCTAssertEqual(Names(url).all, shared.all)
        XCTAssertEqual(Names(url).all.count, 200)
    }
}
