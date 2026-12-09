import XCTest
@testable import MomentsCore

final class FolderImportQueueTests: XCTestCase {
    private typealias Queue = FolderImportQueue<String>

    func testAFolderPickedWhileOneImportsWaitsItsTurn() {
        var queue = Queue()
        let first = queue.add([("big", "Big")])
        XCTAssertEqual(first?.job, "big")
        XCTAssertNil(queue.add([("small", "Small")]), "the running import is not stopped")
        XCTAssertEqual(queue.running?.job, "big")
        XCTAssertEqual(queue.waiting.map(\.job), ["small"])

        let next = queue.finish(count: 6_000, alreadyThere: 0, itemIDs: ["a"])
        XCTAssertEqual(next?.job, "small")
        XCTAssertNil(queue.finish(count: 500, alreadyThere: 0, itemIDs: ["b"]))
        XCTAssertTrue(queue.isIdle)
        XCTAssertEqual(queue.importedCount, 6_500)
        XCTAssertEqual(queue.imported.map(\.entry.name), ["Big", "Small"])
        XCTAssertTrue(queue.stopped.isEmpty)
        XCTAssertTrue(queue.failed.isEmpty)
    }

    func testTheSameFolderIsNotLinedUpTwice() {
        var queue = Queue()
        _ = queue.add([("big", "Big")])
        XCTAssertNil(queue.add([("big", "Big"), ("small", "Small"), ("small", "Small")]))
        XCTAssertEqual(queue.waiting.map(\.job), ["small"])
    }

    func testStoppingOneLetsTheNextGoOnAndResumeRunsTheStoppedOne() {
        var queue = Queue()
        _ = queue.add([("big", "Big")])
        _ = queue.add([("small", "Small")])

        let next = queue.stop(read: 1_564, total: 6_000)
        XCTAssertEqual(next?.job, "small", "the one waiting goes on")
        XCTAssertEqual(queue.stopped.map(\.entry.job), ["big"])
        XCTAssertEqual(queue.stopped.first?.read, 1_564)
        XCTAssertEqual(queue.stopped.first?.total, 6_000)

        // Resume while another runs: it waits at the end.
        let stoppedID = queue.stopped[0].id
        XCTAssertNil(queue.resume(stoppedID))
        XCTAssertTrue(queue.stopped.isEmpty)
        XCTAssertEqual(queue.waiting.map(\.job), ["big"])
        XCTAssertEqual(queue.finish(count: 500, alreadyThere: 0, itemIDs: [])?.job, "big", "Resume runs the stopped one, not the last picked")
        XCTAssertNil(queue.finish(count: 6_000, alreadyThere: 0, itemIDs: []))
        XCTAssertEqual(queue.importedCount, 6_500)
    }

    func testResumeWhenNothingRunsStartsAtOnceAndStartsANewSummary() {
        var queue = Queue()
        _ = queue.add([("small", "Small")])
        _ = queue.finish(count: 40, alreadyThere: 0, itemIDs: [])
        _ = queue.add([("big", "Big")])
        _ = queue.stop(read: nil, total: nil)
        XCTAssertTrue(queue.isIdle)

        let resumed = queue.resume(queue.stopped[0].id)
        XCTAssertEqual(resumed?.job, "big")
        XCTAssertTrue(queue.imported.isEmpty, "a new start forgets the last summary")
    }

    func testPickingAStoppedFolderAgainRunsItAgain() {
        var queue = Queue()
        _ = queue.add([("big", "Big")])
        _ = queue.stop(read: 10, total: 100)
        XCTAssertEqual(queue.add([("big", "Big")])?.job, "big")
        XCTAssertTrue(queue.stopped.isEmpty)
    }

    func testAFailureDoesNotStopTheOthersAndTryAgainRunsOnlyIt() {
        var queue = Queue()
        _ = queue.add([("shots", "Shots"), ("trip", "Trip"), ("junk", "Junk")])
        XCTAssertEqual(queue.running?.job, "shots")
        XCTAssertEqual(queue.fail(reason: "only screenshots")?.job, "trip")
        XCTAssertEqual(queue.finish(count: 30, alreadyThere: 0, itemIDs: [])?.job, "junk")
        XCTAssertNil(queue.fail(reason: "nothing readable"))
        XCTAssertEqual(queue.failed.map(\.reason), ["only screenshots", "nothing readable"])
        XCTAssertEqual(queue.importedCount, 30)

        let retried = queue.retry(queue.failed[1].id)
        XCTAssertEqual(retried?.job, "junk")
        XCTAssertEqual(queue.failed.map(\.entry?.job), ["shots"])
    }

    func testANoteIsSaidButNeverRunAgain() {
        var queue = Queue()
        queue.note("nothing to import")
        XCTAssertEqual(queue.failed.count, 1)
        XCTAssertNil(queue.failed[0].entry)
        XCTAssertNil(queue.retry(queue.failed[0].id))
        XCTAssertNil(queue.resumeAll())
        queue.dismissFailed(queue.failed[0].id)
        XCTAssertTrue(queue.failed.isEmpty)
    }

    func testResumeAllRunsStoppedAndFailedInTheOrderTheyWereAsked() {
        var queue = Queue()
        _ = queue.add([("a", "A"), ("b", "B"), ("c", "C")])
        _ = queue.stop(read: 1, total: 2)
        _ = queue.fail(reason: "no")
        _ = queue.finish(count: 1, alreadyThere: 0, itemIDs: [])
        XCTAssertEqual(queue.resumeAll()?.job, "a")
        XCTAssertEqual(queue.waiting.map(\.job), ["b"])
        XCTAssertTrue(queue.stopped.isEmpty)
        XCTAssertTrue(queue.failed.isEmpty)
    }

    func testClosingLinesAndTheSummary() {
        var queue = Queue()
        _ = queue.add([("a", "A"), ("b", "B")])
        _ = queue.stop(read: nil, total: nil)
        _ = queue.finish(count: 3, alreadyThere: 2, itemIDs: ["x", "y", "z"])
        XCTAssertEqual(queue.alreadyThereCount, 2)
        queue.dismissStopped(queue.stopped[0].id)
        XCTAssertTrue(queue.stopped.isEmpty)
        queue.dismissSummary()
        XCTAssertEqual(queue.importedCount, 0)
        XCTAssertTrue(queue.isIdle)
    }

    func testEndingWithNothingRunningChangesNothing() {
        var queue = Queue()
        XCTAssertNil(queue.finish(count: 1, alreadyThere: 0, itemIDs: []))
        XCTAssertNil(queue.stop(read: nil, total: nil))
        XCTAssertNil(queue.fail(reason: "x"))
        XCTAssertTrue(queue.imported.isEmpty)
        XCTAssertTrue(queue.stopped.isEmpty)
        XCTAssertTrue(queue.failed.isEmpty)
    }

    // MARK: - Screenshots and files Moments can't read (review item 3)

    func testAFolderOfOnlyScreenshotsOrUnreadableFilesGetsALineOfItsOwn() {
        var queue = Queue()
        let junk: [URL] = (1...5).map { URL(fileURLWithPath: "/synthetic/junk/IMG_800\($0).jpg") }
        _ = queue.add([("shots", "shots"), ("junk", "junk"), ("good", "good")])

        XCTAssertEqual(queue.finish(count: 0, alreadyThere: 0, itemIDs: [], screenshots: 7)?.job, "junk")
        XCTAssertEqual(queue.finish(count: 0, alreadyThere: 0, itemIDs: [], unreadable: junk)?.job, "good", "nothing in them stops the ones waiting")
        XCTAssertNil(queue.finish(count: 30, alreadyThere: 0, itemIDs: ["a"]))

        XCTAssertEqual(queue.leftOut.map(\.entry.job), ["shots", "junk"])
        XCTAssertEqual(queue.leftOut[0].screenshots, 7)
        XCTAssertEqual(queue.leftOut[1].unreadable, junk)
        XCTAssertEqual(queue.imported.map(\.entry.job), ["good"], "only the folder with photos is in the summary")
        XCTAssertEqual(queue.importedCount, 30)
        XCTAssertTrue(queue.unreadableFiles.isEmpty)
        XCTAssertTrue(queue.failed.isEmpty, "nothing to try again")
        XCTAssertTrue(queue.isIdle)

        // Its line stays when the next line starts, until it is closed.
        _ = queue.add([("other", "other")])
        XCTAssertEqual(queue.leftOut.count, 2)
        queue.dismissLeftOut(queue.leftOut[0].id)
        XCTAssertEqual(queue.leftOut.map(\.entry.job), ["junk"])
        XCTAssertNil(queue.resumeAll(), "nothing to run again")
    }

    /// "Also Import" needs the screenshots each import left out, by folder.
    func testTheScreenshotsLeftOutAreKeptForAlsoImport() {
        var queue = Queue()
        let shots: [URL] = (1...2).map { URL(fileURLWithPath: "/synthetic/a/Screenshot \($0).png") }
        let only: [URL] = [URL(fileURLWithPath: "/synthetic/shots/Screenshot 1.png")]
        _ = queue.add([("a", "a"), ("b", "b"), ("shots", "shots")])
        _ = queue.finish(count: 10, alreadyThere: 0, itemIDs: ["x"], screenshots: 2, screenshotFiles: shots)
        _ = queue.finish(count: 5, alreadyThere: 0, itemIDs: ["y"])
        XCTAssertNil(queue.finish(count: 0, alreadyThere: 0, itemIDs: [], screenshots: 1, screenshotFiles: only))

        XCTAssertEqual(queue.leftOutScreenshots.map(\.entry.job), ["a"], "only imports that left screenshots out")
        XCTAssertEqual(queue.leftOutScreenshots.first?.files, shots)
        XCTAssertEqual(queue.leftOut.first?.screenshotFiles, only)
        queue.dismissSummary()
        XCTAssertTrue(queue.leftOutScreenshots.isEmpty, "they go with the summary")
    }

    func testUnreadableFilesBesidePhotosAreSaidUntilTheirLineIsClosed() {
        var queue = Queue()
        let bad: [URL] = (1...10).map { URL(fileURLWithPath: "/synthetic/mixed/IMG_900\($0).jpg") }
        _ = queue.add([("mixed", "mixed")])
        XCTAssertNil(queue.finish(count: 30, alreadyThere: 0, itemIDs: ["a"], screenshots: 2, unreadable: bad))

        XCTAssertEqual(queue.importedCount, 30)
        XCTAssertEqual(queue.screenshotCount, 2)
        XCTAssertEqual(queue.unreadableFiles, bad)
        XCTAssertTrue(queue.leftOut.isEmpty)

        // The summary goes; the files that could not be read stay.
        queue.dismissSummary()
        XCTAssertEqual(queue.unreadableFiles, bad)
        _ = queue.add([("other", "other")])
        XCTAssertEqual(queue.unreadableFiles, bad, "a new line doesn't close it")
        queue.dismissUnreadable()
        XCTAssertTrue(queue.unreadableFiles.isEmpty)
    }

    func testImportingAFolderAgainReplacesWhatItLeftOut() {
        var queue = Queue()
        let bad: [URL] = [URL(fileURLWithPath: "/synthetic/mixed/IMG_9001.jpg")]
        _ = queue.add([("mixed", "mixed")])
        _ = queue.finish(count: 3, alreadyThere: 0, itemIDs: ["a"], unreadable: bad)
        _ = queue.add([("junk", "junk")])
        _ = queue.finish(count: 0, alreadyThere: 0, itemIDs: [], unreadable: bad)

        // Chosen again: what each left out before is not said twice.
        XCTAssertEqual(queue.add([("mixed", "mixed"), ("junk", "junk")])?.job, "mixed")
        XCTAssertTrue(queue.unreadableFiles.isEmpty)
        XCTAssertTrue(queue.leftOut.isEmpty)
    }

    func testPhotosAlreadyThereBesideUnreadableFilesStayInTheSummary() {
        var queue = Queue()
        let bad: [URL] = [URL(fileURLWithPath: "/synthetic/again/IMG_9001.jpg")]
        _ = queue.add([("again", "again")])
        _ = queue.finish(count: 0, alreadyThere: 3, itemIDs: [], unreadable: bad)
        XCTAssertEqual(queue.imported.map(\.alreadyThere), [3])
        XCTAssertEqual(queue.unreadableFiles, bad)
        XCTAssertTrue(queue.leftOut.isEmpty)
    }

    func testPhotosThatJoinedAChapterAreSaidUntilUndone() {
        var queue = Queue()
        let joined = SameTripJoin.Joined(
            chapterID: "kyoto",
            chapterName: "Kyoto",
            photoIDs: ["a", "b"],
            ownChapterID: "own",
            ownChapterName: "Camera",
            startBefore: nil,
            endBefore: nil,
            startAfter: nil,
            endAfter: nil
        )
        _ = queue.add([("camera", "camera"), ("phone", "phone")])
        _ = queue.finish(count: 5, alreadyThere: 0, itemIDs: ["a", "b", "c", "d", "e"], joined: [joined])
        _ = queue.finish(count: 2, alreadyThere: 0, itemIDs: ["f", "g"])
        XCTAssertEqual(queue.joined, [joined])
        XCTAssertEqual(queue.importedCount, 7)

        queue.forgetJoins()
        XCTAssertEqual(queue.joined, [])
        XCTAssertEqual(queue.importedCount, 7, "the photos stay imported")
        _ = queue.add([("next", "next")])
        XCTAssertEqual(queue.joined, [], "a new line starts a new summary")
    }
}
