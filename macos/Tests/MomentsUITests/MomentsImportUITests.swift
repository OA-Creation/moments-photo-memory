import XCTest

final class MomentsImportUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Stop at the first failure: a test must never keep clicking once Moments
        // is not the frontmost app, or its clicks land in other apps.
        continueAfterFailure = false
    }

    private let timeout: TimeInterval = 15

    /// An import ends on the photos: no sheet to work through. The photos
    /// persist, a second import adds nothing, and the video plays.
    func testFolderImportPersistsAndOpensOnThePhotos() throws {
        guard let folderPath = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_FOLDER"],
              !folderPath.isEmpty else {
            throw XCTSkip("MOMENTS_UI_IMPORT_FOLDER was not supplied")
        }

        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }

        let folderURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        let app = launch(storeDirectory: storeDirectory)
        let initialCount = photoCount(in: app)
        XCTAssertEqual(initialCount, 0, "The isolated import store must start empty")

        try importFolder(folderURL, in: app, screenshotPrefix: "import-01")
        // Straight to the photos: nothing to confirm, no banner asking for work.
        XCTAssertFalse(element(in: app, identifier: "import.review").exists, "The import review sheet is back")
        XCTAssertFalse(element(in: app, identifier: "library.review-banner").exists, "The to-confirm banner is back")
        let importedCount = photoCount(in: app)
        XCTAssertGreaterThan(importedCount, initialCount, "The folder import did not add any photos")
        capture(app, named: "import-05-photos-after-import-evidence")

        XCTContext.runActivity(named: "Cancel a second import when it is still running") { activity in
            guard openImportPanel(folderURL, in: app) else {
                addNote("The folder picker could not be opened for the cancellation check.", to: activity)
                return
            }
            let progress = element(in: app, identifier: "import.progress.indicator")
            if progress.waitForExistence(timeout: 3) {
                capture(app, named: "import-02-cancelling", activity: activity)
                let cancel = element(in: app, identifier: "import.cancel")
                if cancel.waitForExistence(timeout: 2) {
                    cancel.click()
                    _ = element(in: app, identifier: "import.resume").waitForExistence(timeout: timeout)
                    capture(app, named: "import-03-cancelled", activity: activity)
                } else {
                    addNote("The import completed before a cancel control was exposed.", to: activity)
                }
            } else {
                addNote("The second import completed before a progress indicator was exposed.", to: activity)
            }
        }

        try importFolder(folderURL, in: app, screenshotPrefix: "import-04")
        // The library card shows the empty-memory placeholder as a thin line.
        capture(app, named: "import-18-empty-memory-placeholder")
        XCTAssertEqual(photoCount(in: app), importedCount, "Re-importing the same folder created duplicates")

        app.terminate()
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        // Populated library relaunches on Recent by default; switch to Moments
        // to verify the persisted photo count, memories, and video playback.
        XCTAssertTrue(element(in: app, identifier: "recent.page").waitForExistence(timeout: timeout), "Populated library did not relaunch on Recent")
        app.openMomentsLibrary(timeout: timeout)
        let persistedPhotoCount = photoCount(in: app)
        XCTAssertEqual(persistedPhotoCount, importedCount, "Imported photos were not persisted across relaunch")
        capture(app, named: "import-11-relaunched")

        let memory = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.memory."))
            .firstMatch
        XCTAssertTrue(memory.waitForExistence(timeout: timeout), "An imported photo's memory line was not visible after relaunch")

        exerciseVideoPlayback(in: app)
    }

    /// A folder picked while another one imports waits its turn (review
    /// item 2): the first goes on to its end, its line says one more folder
    /// is waiting, nothing is stopped on the way, and in the end every photo
    /// of all three folders is in, with one line saying how many came in.
    /// Before, picking the second folder stopped the first, and none of its
    /// photos came in. In Chinese, to set beside the agreed picture, whose
    /// folders were "相机 2024" and "周末".
    func testAFolderPickedDuringAnImportWaitsItsTurn() throws {
        // Made by ui-tests.yml with scripts/make_synthetic_photo_folder.swift.
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let folders = URL(fileURLWithPath: root, isDirectory: true)
        let small: URL = folders.appendingPathComponent("small", isDirectory: true)
        let big: URL = folders.appendingPathComponent("Camera 2024", isDirectory: true)
        let mid: URL = folders.appendingPathComponent("Weekend", isDirectory: true)
        let smallCount: Int = try photoFileCount(in: small)
        let bigCount: Int = try photoFileCount(in: big)
        let midCount: Int = try photoFileCount(in: mid)
        // The app holds an import after its first 500 files while the hold
        // file exists (DEBUG only), so the second folder is surely picked
        // while the first still reads, however fast the Mac.
        XCTAssertGreaterThan(bigCount, 500, "The big folder is too small to be held while the second one is picked")
        XCTAssertLessThanOrEqual(max(smallCount, midCount), 500, "A small folder would be held too")

        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-line-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let hold = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-hold-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: hold) }
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans", extra: ["-MomentsUITestImportHoldFile", hold.path])

        try importFolder(small, in: app, screenshotPrefix: "import-line-01")
        XCTAssertEqual(waitForPhotoCount(smallCount, in: app), smallCount, "The small folder did not come in whole")

        let probe = element(in: app, identifier: "import.finished")
        let before: String = probe.label
        XCTAssertTrue(FileManager.default.createFile(atPath: hold.path, contents: Data()), "Could not make the hold file")
        XCTAssertTrue(openImportPanel(big, in: app), "The folder panel did not open for the big folder")
        XCTAssertTrue(
            element(in: app, identifier: "import.progress.indicator").waitForExistence(timeout: timeout),
            "The big folder's import shows no progress"
        )
        XCTAssertTrue(openImportPanel(mid, in: app), "The folder panel did not open for the second folder")
        // Picked while the big folder imports: it waits, nothing stops.
        XCTAssertTrue(
            element(in: app, identifier: "import.waiting").waitForExistence(timeout: timeout),
            "The line does not say a folder is waiting (\(probe.label))"
        )
        XCTAssertTrue(element(in: app, identifier: "import.cancel").exists, "The running import has no Cancel")
        XCTAssertFalse(element(in: app, identifier: "import.stopped").exists, "Picking a second folder stopped the first")
        capture(app, named: "import-line-02-waiting-evidence")
        try FileManager.default.removeItem(at: hold)

        let finished = NSPredicate(format: "label != %@", before)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation(for: finished, evaluatedWith: probe)], timeout: 300), .completed,
            "The two imports did not finish (\(probe.label))"
        )
        XCTAssertTrue(element(in: app, identifier: "import.summary").waitForExistence(timeout: 5), "No line says how many photos came in")
        XCTAssertTrue(element(in: app, identifier: "import.summary.view").exists, "The summary has no View")
        XCTAssertFalse(element(in: app, identifier: "import.stopped").exists, "An import was stopped on the way")
        XCTAssertFalse(element(in: app, identifier: "import.failed").exists, "An import failed on the way")
        capture(app, named: "import-line-03-summary-evidence")
        let expected: Int = smallCount + bigCount + midCount
        XCTAssertEqual(waitForPhotoCount(expected, in: app), expected, "Not every photo of the three folders came in")
    }

    /// Review item 1: the first import, from the page an empty library opens
    /// on. While the folder comes in, the page says so, the import's progress
    /// stands where the buttons were with Cancel, and both buttons rest;
    /// Cancel keeps the page with a line to resume from and wakes the
    /// buttons; once it is in, the photos show. The hold keeps the import
    /// reading after 500 photos, so the page is checked mid-import however
    /// fast the Mac. In Chinese, to set beside the agreed picture.
    func testTheFirstImportShowsItsProgressAndRestsTheButtons() throws {
        // Made by ui-tests.yml with scripts/make_synthetic_photo_folder.swift.
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let big: URL = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("Camera 2024", isDirectory: true)
        let bigCount: Int = try photoFileCount(in: big)
        XCTAssertGreaterThan(bigCount, 500, "The folder is too small to be held mid-import")

        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-first-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let hold = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-hold-\(UUID().uuidString)")
        XCTAssertTrue(FileManager.default.createFile(atPath: hold.path, contents: Data()), "Could not make the hold file")
        defer { try? FileManager.default.removeItem(at: hold) }
        // A new person's page, whatever this Mac's earlier runs left behind.
        let extra: [String] = ["-moments.library.firstLaunchCompleted", "NO", "-MomentsUITestImportHoldFile", hold.path]
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans", extra: extra)

        let page = element(in: app, identifier: "library.firstLaunch")
        XCTAssertTrue(page.waitForExistence(timeout: timeout), "The empty library does not open on the first-launch page")
        let folderButton = app.buttons["library.importFolder"]
        let photosButton = app.buttons["library.importPhotos"]
        XCTAssertTrue(folderButton.waitForExistence(timeout: timeout), "The first-launch page has no Import Folder button")
        XCTAssertTrue(folderButton.isEnabled, "Import Folder rests before anything is imported")
        let probe = element(in: app, identifier: "import.finished")
        XCTAssertTrue(probe.waitForExistence(timeout: timeout), "The app does not say when an import ends")
        let before: String = probe.label

        XCTAssertTrue(openImportPanel(big, in: app, from: folderButton), "The page's Import Folder did not open the folder panel")
        let count = element(in: app, identifier: "import.progress.count")
        XCTAssertTrue(count.waitForExistence(timeout: timeout), "The first-launch page shows no progress (\(probe.label))")
        XCTAssertTrue(page.exists, "The page went away before any photo came in")
        XCTAssertTrue(element(in: app, identifier: "import.progress.indicator").exists, "The progress has no bar")
        XCTAssertTrue(element(in: app, identifier: "import.cancel").exists, "The progress has no Cancel")
        XCTAssertFalse(folderButton.isEnabled, "Import Folder can still be clicked during the import")
        XCTAssertFalse(photosButton.isEnabled, "Import from Apple Photos can still be clicked during the import")
        // A Mac's text keeps its words in the value, not the label.
        let line = element(in: app, identifier: "library.firstLaunch.line")
        let lineText: String = line.label + (line.value as? String ?? "")
        XCTAssertTrue(lineText.contains("读完就会出现在这里"), "The page's line does not say what is happening: \(lineText)")
        capture(app, named: "first-import-02-importing-evidence")

        // Cancel keeps the page with nothing imported, says where the folder
        // stopped and wakes the buttons; Resume carries on from there.
        element(in: app, identifier: "import.cancel").click()
        let resume = element(in: app, identifier: "import.resume")
        XCTAssertTrue(resume.waitForExistence(timeout: timeout), "Cancel left no line to resume the folder from (\(probe.label))")
        XCTAssertTrue(page.exists, "The page went away after Cancel, with nothing imported")
        XCTAssertTrue(folderButton.isEnabled, "Import Folder stays greyed after Cancel")
        XCTAssertTrue(photosButton.isEnabled, "Import from Apple Photos stays greyed after Cancel")
        try FileManager.default.removeItem(at: hold)
        resume.click()

        let finished = NSPredicate(format: "label != %@", before)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation(for: finished, evaluatedWith: probe)], timeout: 300), .completed,
            "The first import did not finish (\(probe.label))"
        )
        // The summary goes by itself after a few seconds: looked at first.
        XCTAssertTrue(element(in: app, identifier: "import.summary").waitForExistence(timeout: 5), "No line says how many photos came in")
        // The page goes once the Library has taken the save in, a moment
        // after the import ends.
        XCTAssertTrue(waitForDisappearance(page, seconds: 60), "The first-launch page stayed after the photos came in")
        capture(app, named: "first-import-03-done-evidence")
        XCTAssertEqual(waitForPhotoCount(bigCount, in: app), bigCount, "Not every photo of the folder came in")
    }

    /// A new Mac whose library is still coming from iCloud: the import says
    /// so and can be stopped, and then nothing came in. In Chinese and German.
    func testAnImportWaitsForTheLibraryFromICloudAndCanBeStopped() throws {
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let small: URL = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("small", isDirectory: true)
        let lines: [(language: String, words: String)] = [
            ("zh-Hans", "正在与 iCloud 重新同步你的资料库"), ("de", "Deine Mediathek wird wieder mit iCloud synchronisiert")
        ]
        for line in lines {
            let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("moments-ui-import-wait-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: storeDirectory) }
            let app = launch(storeDirectory: storeDirectory, language: line.language, extra: ["-MomentsUITestLibraryComing", "YES"])
            XCTAssertTrue(openImportPanel(small, in: app), "The folder panel did not open")
            XCTAssertTrue(text(in: app, containing: line.words).waitForExistence(timeout: timeout), "The import does not say what it waits for")
            capture(app, named: "import-wait-\(line.language)-evidence")
            element(in: app, identifier: "import.cancel").click()
            XCTAssertTrue(element(in: app, identifier: "import.resume").waitForExistence(timeout: timeout), "Cancel did not stop the wait")
            capture(app, named: "import-wait-\(line.language)-stopped-evidence")
            XCTAssertEqual(photoCount(in: app), 0, "Photos came in although the import was stopped")
            app.terminate()
        }
    }

    /// Review item 3, after photos are in: a folder of only screenshots
    /// brings nothing in and says why, with no spinner and no 0/0; a folder
    /// of 30 photos and 10 files that aren't pictures brings in the 30 and
    /// names the 10, with View. In Chinese, to set beside the agreed picture.
    func testAFolderWithNothingToImportSaysWhyAndUnreadableFilesStayOut() throws {
        // Made by ui-tests.yml: small, shots (7 screenshots) and mixed (30
        // synthetic photos and 10 files of random bytes named .jpg).
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let folders = URL(fileURLWithPath: root, isDirectory: true)
        let small: URL = folders.appendingPathComponent("small", isDirectory: true)
        let smallCount: Int = try photoFileCount(in: small)
        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-errors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans")

        try importFolder(small, in: app, screenshotPrefix: "import-errors-00")
        XCTAssertEqual(waitForPhotoCount(smallCount, in: app), smallCount, "The small folder did not come in whole")

        try importFolder(folders.appendingPathComponent("shots", isDirectory: true), in: app, screenshotPrefix: "import-errors-01")
        XCTAssertTrue(element(in: app, identifier: "import.leftOut").waitForExistence(timeout: 5), "No line says why nothing came in")
        XCTAssertTrue(text(in: app, containing: "只有 7 张截图").exists, "The line does not say the folder holds only screenshots")
        XCTAssertFalse(element(in: app, identifier: "import.progress").exists, "A progress line is still turning")
        XCTAssertFalse(element(in: app, identifier: "import.failed").exists, "Only screenshots was said as a failure")
        XCTAssertEqual(photoCount(in: app), smallCount, "Screenshots came in")
        XCTAssertTrue(element(in: app, identifier: "import.leftOut.alsoImport").exists, "The line has no Also Import")
        capture(app, named: "import-errors-01-screenshots-evidence")
        element(in: app, identifier: "import.leftOut.close").click()
        XCTAssertTrue(waitForDisappearance(element(in: app, identifier: "import.leftOut"), seconds: 5), "Closing the line did not close it")

        try importFolder(folders.appendingPathComponent("mixed", isDirectory: true), in: app, screenshotPrefix: "import-errors-02")
        XCTAssertEqual(waitForPhotoCount(smallCount + 30, in: app), smallCount + 30, "Not just the 30 photos came in")
        XCTAssertTrue(element(in: app, identifier: "import.unreadable").waitForExistence(timeout: 5), "Nothing says some files couldn't be read")
        XCTAssertTrue(text(in: app, containing: "10 个文件读不了").exists, "The line does not say 10 files couldn't be read")
        XCTAssertTrue(element(in: app, identifier: "import.unreadable.view").exists, "The files that couldn't be read have no View")
        capture(app, named: "import-errors-02-unreadable-evidence")
        // The summary goes by itself; the files that couldn't be read stay.
        XCTAssertTrue(waitForDisappearance(element(in: app, identifier: "import.summary"), seconds: 20), "The summary did not go by itself")
        XCTAssertTrue(element(in: app, identifier: "import.unreadable").exists, "The files that couldn't be read went with the summary")
    }

    /// "Also import screenshots" (maple 2026-12-06): the box sits right
    /// above the folder picker's Import button, unticked, with a line saying
    /// what it is for on the first import. Ticked, a folder of only
    /// screenshots comes in, and they show like any photo. In Chinese, to
    /// set beside the agreed picture.
    func testTickingAlsoImportScreenshotsBringsThemIn() throws {
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let shots = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("shots", isDirectory: true)
        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-screenshots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans")

        try importFolder(shots, in: app, screenshotPrefix: "import-screenshots-00") { (panel: XCUIElement) -> Void in
            let box: XCUIElement = panel.checkBoxes["import.screenshots"]
            XCTAssertTrue(box.waitForExistence(timeout: 5), "The folder picker has no Also import screenshots box")
            XCTAssertEqual("\(box.value ?? "")", "0", "The box starts ticked")
            let hint: XCUIElement = panel.staticTexts.containing(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "聊天记录", "聊天记录")).firstMatch
            XCTAssertTrue(hint.exists, "The first import does not say what the box is for")
            self.capture(app, named: "import-screenshots-00-panel-evidence")
            box.click()
        }
        XCTAssertEqual(waitForPhotoCount(7, in: app), 7, "The 7 screenshots did not come in")
        XCTAssertFalse(element(in: app, identifier: "import.leftOut").exists, "The screenshots were still left out")
        capture(app, named: "import-screenshots-01-shown-evidence")
    }

    /// Review item 3 on a first import: a folder of 5 files that aren't
    /// pictures brings nothing in, so the first-launch page stays, says the
    /// page is still empty, and names the files, with View. In Chinese.
    func testAFirstImportOfOnlyUnreadableFilesLeavesThePageEmptyAndSaysWhy() throws {
        // Made by ui-tests.yml: junk holds 5 files of random bytes named .jpg.
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let junk: URL = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("junk", isDirectory: true)
        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-import-junk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans", extra: ["-moments.library.firstLaunchCompleted", "NO"])
        let page = element(in: app, identifier: "library.firstLaunch")
        XCTAssertTrue(page.waitForExistence(timeout: timeout), "The empty library does not open on the first-launch page")

        try importFolder(junk, in: app, screenshotPrefix: "import-errors-03")
        XCTAssertTrue(element(in: app, identifier: "import.leftOut").waitForExistence(timeout: 5), "No line says why nothing came in")
        XCTAssertTrue(text(in: app, containing: "5 个文件都读不了").exists, "The line does not say the 5 files couldn't be read")
        XCTAssertTrue(element(in: app, identifier: "import.leftOut.view").exists, "The files that couldn't be read have no View")
        XCTAssertTrue(page.exists, "Files that aren't photos filled the library")
        XCTAssertEqual(photoCount(in: app), 0, "Files that aren't photos came in")
        // A Mac's text keeps its words in the value, not the label.
        let line = element(in: app, identifier: "library.firstLaunch.line")
        XCTAssertEqual(line.label + (line.value as? String ?? ""), "「时刻」页还是空的，可以再选一个文件夹。")
        XCTAssertFalse(element(in: app, identifier: "import.progress").exists, "A progress line is still turning")
        capture(app, named: "import-errors-03-junk-evidence")
    }

    /// Review item 16, as Moments comes (its switch on): a camera's photos of a
    /// trip already in Moments, imported after the phone's, go into that
    /// trip's chapter. An untouched chapter takes them in, and the summary
    /// says so with Undo, which gives them a chapter of their own again. A
    /// chapter the person touched (here: a cover picked by hand) is left as
    /// it is, and offers them on its card until Move them here. In Chinese.
    func testACamerasPhotosOfATripAlreadyInMomentsJoinItsChapter() throws {
        // Made by ui-tests.yml with scripts/make_synthetic_trip_folders.swift:
        // Phone holds 200 days at home and two four-day trips (days 60-63
        // and 120-123 of 2024, the second with one more photo a day), Camera
        // A and Camera B a camera's photos of those trips, without GPS.
        guard let root = ProcessInfo.processInfo.environment["MOMENTS_UI_IMPORT_LINE_FOLDERS"],
              !root.isEmpty, FileManager.default.fileExists(atPath: root) else {
            throw XCTSkip("MOMENTS_UI_IMPORT_LINE_FOLDERS was not supplied")
        }
        let folders = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("same-trip", isDirectory: true)
        let phone: URL = folders.appendingPathComponent("Phone", isDirectory: true)
        let cameraA: URL = folders.appendingPathComponent("Camera A", isDirectory: true)
        let cameraB: URL = folders.appendingPathComponent("Camera B", isDirectory: true)
        let phoneCount: Int = try photoFileCount(in: phone)
        let cameraCount: Int = try photoFileCount(in: cameraA)
        XCTAssertEqual(try photoFileCount(in: cameraB), cameraCount, "The two cameras' folders differ")
        // The phone's photos of the second trip: IMG_<day>_<index>.jpg on days 120-123.
        let secondTrip: Int = try FileManager.default.contentsOfDirectory(atPath: phone.path)
            .filter { (name: String) -> Bool in name.hasPrefix("IMG_12") && name.split(separator: "_").count == 3 }
            .count
        XCTAssertGreaterThan(secondTrip, 0, "The phone's folder has no second trip")
        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-same-trip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        // With -MomentsUITesting on the on-disk store, as the page probe runs:
        // the Chapters page then neither asks about the phone's home nor runs
        // the chapter judge or the cover picker, which this test is not
        // about. Without it, on a hosted Mac the app answered no UI query for
        // minutes around that question (12-07, runs 47758724952 and
        // 47760911777; why is not known yet).
        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans", extra: ["-MomentsUITesting"])

        try importFolder(phone, in: app, screenshotPrefix: "same-trip-00")
        XCTAssertEqual(waitForPhotoCount(phoneCount, in: app), phoneCount, "The phone's photos did not come in whole")

        // The first trip's chapter, untouched, takes the camera's photos.
        // An import's line, and the probe that says it ended, are on the
        // Moments page, above the photos.
        try importFolder(cameraA, in: app, screenshotPrefix: "same-trip-01", holdsSummary: true)
        let undo = element(in: app, identifier: "import.summary.undoJoins")
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "The summary has no Undo for photos that joined a chapter")
        XCTAssertTrue(text(in: app, containing: "其中 \(cameraCount) 张并进了「").exists, "The summary does not say the photos joined a chapter")
        capture(app, named: "same-trip-01-joined-evidence")
        undo.click()
        XCTAssertTrue(waitForDisappearance(undo, seconds: 5), "Undo stayed after it was clicked")
        XCTAssertFalse(text(in: app, containing: "并进了「").exists, "The summary still says the photos joined a chapter")

        // The second trip's chapter, touched by picking its cover, only offers
        // them. It is told apart by its count. Most of the print behind lies
        // under the one in front: the strip of it on the left is clicked, as
        // a person would.
        element(in: app, identifier: "sidebar.trips").click()
        let tripID: String = try XCTUnwrap(chapterID(holding: secondTrip, in: app), "No chapter holds the phone's second trip")
        let behind = element(in: app, identifier: "trips.cover.back.\(tripID)")
        XCTAssertTrue(behind.exists, "The second trip's chapter has no cover to pick")
        let front = element(in: app, identifier: "trips.cover.front.\(tripID)")
        let behindID: String = (behind.value as? String) ?? ""
        behind.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).click()
        let picked = NSPredicate(format: "value == %@", behindID)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation(for: picked, evaluatedWith: front)], timeout: timeout), .completed,
            "Clicking the print behind did not make it the cover"
        )
        element(in: app, identifier: "sidebar.library").click()
        try importFolder(cameraB, in: app, screenshotPrefix: "same-trip-02")
        XCTAssertFalse(element(in: app, identifier: "import.summary.undoJoins").exists, "The touched chapter took the photos without asking")
        element(in: app, identifier: "sidebar.trips").click()
        let offer = element(in: app, identifier: "trips.newPhotos.\(tripID)")
        XCTAssertTrue(offer.waitForExistence(timeout: timeout), "The touched chapter does not offer the camera's photos")
        XCTAssertTrue(text(in: app, containing: "这几天还有 \(cameraCount) 张新照片").exists, "The offer does not say how many photos")
        let card = element(in: app, identifier: "trips.card.\(tripID)")
        XCTAssertTrue(card.staticTexts.matching(says("\(secondTrip) 张")).firstMatch.exists, "The offer changed the chapter")
        capture(app, named: "same-trip-02-offer-evidence")
        element(in: app, identifier: "trips.newPhotos.add.\(tripID)").click()
        XCTAssertTrue(waitForDisappearance(offer, seconds: timeout), "Move them here left the offer")
        XCTAssertTrue(text(in: app, containing: "并进了 \(cameraCount) 张").waitForExistence(timeout: timeout), "Nothing says the photos moved")
        let grown = card.staticTexts.matching(says("\(secondTrip + cameraCount) 张")).firstMatch
        XCTAssertTrue(grown.waitForExistence(timeout: timeout), "The chapter does not hold the camera's photos")
        capture(app, named: "same-trip-03-moved-evidence")
    }

    /// The Library's count once it reaches `expected`, or what it shows after
    /// `seconds`: the Library takes in a big save in slices, a moment after
    /// the import ends.
    private func waitForPhotoCount(_ expected: Int, in app: XCUIApplication, seconds: TimeInterval = 30) -> Int {
        let deadline = Date().addingTimeInterval(seconds)
        var count: Int = photoCount(in: app)
        while count != expected && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            count = photoCount(in: app)
        }
        return count
    }

    /// The photos the synthetic folder holds.
    private func photoFileCount(in folder: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { (name: String) -> Bool in name.lowercased().hasSuffix(".jpg") }
            .count
    }

    /// The imported video plays in the large viewer. Showing the player once
    /// aborted the app, because nothing linked AVKit. The video is found by
    /// the mark on its thumbnail.
    private func exerciseVideoPlayback(in app: XCUIApplication) {
        element(in: app, identifier: "sidebar.library").click()
        let mark = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.kind.video."))
            .firstMatch
        // The Library grid is lazy, so scroll until the video's card is built.
        var found = mark.waitForExistence(timeout: 5)
        let grid = app.scrollViews.firstMatch
        for _ in 0..<12 where !found && grid.exists {
            grid.scroll(byDeltaX: 0, deltaY: -500)
            found = mark.waitForExistence(timeout: 1)
        }
        XCTAssertTrue(found, "The imported video has no video mark in the Library")
        let clipID = String(mark.identifier.dropFirst("library.kind.video.".count))
        let clip = element(in: app, identifier: "library.photo.\(clipID)")
        XCTAssertTrue(clip.waitForExistence(timeout: timeout), "The imported video is not in the Library")
        clip.doubleClick()
        XCTAssertTrue(element(in: app, identifier: "viewer").waitForExistence(timeout: timeout), "Double click did not open the video")
        let viewer = element(in: app, identifier: "viewer")
        XCTAssertTrue(
            element(in: app, identifier: "viewer.video").waitForExistence(timeout: timeout),
            "The viewer shows no player for the video. Viewer contents:\n\(viewer.debugDescription)"
        )
        // Give the player time to load and start; the old crash came on first show.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(app.state, .runningForeground, "Moments quit while showing the video")
        capture(app, named: "import-21-video-playing-evidence")
        let close = element(in: app, identifier: "viewer.close")
        if close.exists { close.click() } else { app.typeKey(.escape, modifierFlags: []) }
    }

    private func launch(storeDirectory: URL, language: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITestStoreDirectory", storeDirectory.path,
            "-ApplePersistenceIgnoreState", "YES",
            "-NSQuitAlwaysKeepsWindows", "NO"
        ] + extra
        if let language {
            app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", language]
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: timeout), "Moments opened no window")
        XCTAssertTrue(window.isHittable, "The Moments window is covered or off screen")
        return app
    }

    /// `holdsSummary`: the pointer rests on the summary once the import
    /// ends, so it stays (it goes by itself a few seconds later otherwise).
    private func importFolder(
        _ folder: URL,
        in app: XCUIApplication,
        screenshotPrefix: String,
        holdsSummary: Bool = false,
        beforeChoosing: ((XCUIElement) -> Void)? = nil
    ) throws {
        // The app counts the folder imports that ran to the end.
        let probe = element(in: app, identifier: "import.finished")
        guard probe.waitForExistence(timeout: timeout) else {
            // What the window shows instead, printed in the job log.
            capture(app, named: "\(screenshotPrefix)-no-probe-evidence")
            let cards: Int = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.card.")).count
            let onMoments: Bool = element(in: app, identifier: "library.photoCount").exists
            let viewer: Bool = element(in: app, identifier: "viewer").exists
            XCTFail("The app does not say when an import ends (Moments page: \(onMoments), viewer: \(viewer), chapter cards: \(cards))")
            return
        }
        let before = probe.label
        guard openImportPanel(folder, in: app, beforeChoosing: beforeChoosing) else {
            XCTFail("The folder import panel could not be opened")
            return
        }

        let progress = element(in: app, identifier: "import.progress.indicator")
        if progress.waitForExistence(timeout: 3) {
            capture(app, named: "\(screenshotPrefix)-progress")
        } else {
            XCTContext.runActivity(named: "Progress indicator timing") { activity in
                addNote("The import completed before the progress indicator could be observed.", to: activity)
            }
        }

        let finished = NSPredicate(format: "label != %@", before)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: finished, evaluatedWith: probe)], timeout: 90), .completed, "The import did not finish (\(probe.label))")
        if holdsSummary {
            let summary = element(in: app, identifier: "import.summary")
            XCTAssertTrue(summary.waitForExistence(timeout: 5), "No line says how many photos came in")
            summary.hover()
        }
        capture(app, named: "\(screenshotPrefix)-finished")
    }

    /// The id of the chapter whose card says it holds `count` photos.
    private func chapterID(holding count: Int, in app: XCUIApplication) -> String? {
        let cards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "trips.card."))
        guard cards.firstMatch.waitForExistence(timeout: timeout) else { return nil }
        let holds: NSPredicate = says("\(count) 张")
        for card in cards.allElementsBoundByIndex {
            let id = String(card.identifier.dropFirst("trips.card.".count))
            guard !id.hasPrefix("name."), !id.hasPrefix("dates."), card.staticTexts.matching(holds).firstMatch.exists else { continue }
            return id
        }
        return nil
    }

    /// Text that says `part`: a Mac's text keeps its words in the value.
    private func says(_ part: String) -> NSPredicate {
        NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", part, part)
    }

    /// Picks `folder` in the folder panel, opened by `button` or else by
    /// File > Import Folder… (which works whether or not the library is empty).
    private func openImportPanel(_ folder: URL, in app: XCUIApplication, from button: XCUIElement? = nil, beforeChoosing: ((XCUIElement) -> Void)? = nil) -> Bool {
        if let button {
            button.click()
        } else {
            app.typeKey("i", modifierFlags: [.command, .shift])
        }

        // NSOpenPanel is exposed by macOS accessibility as a dialog rather
        // than a SwiftUI sheet.
        let panel = app.dialogs["open-panel"]
        guard panel.waitForExistence(timeout: timeout) else { return false }
        app.typeKey("g", modifierFlags: [.command, .shift])

        let locationSheet = app.sheets.firstMatch
        let pathField = locationSheet.textFields.firstMatch
        guard pathField.waitForExistence(timeout: timeout) else { return false }
        pathField.click()
        pathField.typeKey("a", modifierFlags: .command)
        pathField.typeText(folder.path)
        pathField.typeKey(.return, modifierFlags: [])

        guard panel.waitForExistence(timeout: timeout) else { return false }
        // The app's own button title, in English, Chinese or German.
        let titled: NSPredicate = NSPredicate(format: "title IN %@ OR label IN %@", ["Import", "导入", "Importieren"], ["Import", "导入", "Importieren"])
        let chooseButton = panel.buttons.matching(titled).firstMatch
        guard chooseButton.waitForExistence(timeout: timeout) else { return false }
        beforeChoosing?(panel)
        chooseButton.click()
        return true
    }

    /// Product #12 (`first-launch.empty`): the empty first-launch page places
    /// "Import from Apple Photos…" above "Import Folder…" as the primary action
    /// and shows quiet partner-invite / same-Apple-Account sync guidance below.
    func testFirstLaunchPrioritizesApplePhotosAndShowsJoinGuidance() throws {
        let storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moments-ui-first-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }

        let app = launch(storeDirectory: storeDirectory, language: "zh-Hans", extra: ["-moments.library.firstLaunchCompleted", "NO"])
        let page = element(in: app, identifier: "library.firstLaunch")
        XCTAssertTrue(page.waitForExistence(timeout: timeout), "First-launch page did not appear")

        let photosButton = app.buttons["library.importPhotos"]
        let folderButton = app.buttons["library.importFolder"]
        let hint = element(in: app, identifier: "library.firstLaunch.hint")
        XCTAssertTrue(photosButton.waitForExistence(timeout: timeout), "Import from Apple Photos button missing")
        XCTAssertTrue(folderButton.waitForExistence(timeout: timeout), "Import Folder button missing")
        XCTAssertTrue(hint.waitForExistence(timeout: timeout), "Join/sync guidance line missing")
        XCTAssertLessThan(photosButton.frame.minY, folderButton.frame.minY, "Import from Apple Photos should sit above Import Folder")
        let hintText = hint.label + (hint.value as? String ?? "")
        XCTAssertTrue(hintText.contains("共享链接"), "Unexpected first-launch guidance text: \(hintText)")
        capture(app, named: "w1ep3-01-first-launch-zh")
    }

    private func photoCount(in app: XCUIApplication) -> Int {
        let count = element(in: app, identifier: "library.photoCount")
        guard count.waitForExistence(timeout: timeout) else {
            // An empty library shows the first-launch import screen instead of a count.
            return element(in: app, identifier: "library.firstLaunch").exists ? 0 : -1
        }
        let raw = count.value as? String ?? ""
        return Int(raw.filter { $0.isNumber }) ?? -1
    }

    private func capture(_ app: XCUIApplication, named name: String, activity: XCTActivity? = nil) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        if let activity {
            activity.add(attachment)
        } else {
            add(attachment)
        }
    }

    private func addNote(_ message: String, to activity: XCTActivity) {
        let attachment = XCTAttachment(string: message)
        attachment.name = "note"
        attachment.lifetime = .keepAlways
        activity.add(attachment)
    }

    /// A line of text in the window that holds `part`.
    private func text(in app: XCUIApplication, containing part: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", part, part)).firstMatch
    }

    private func waitForDisappearance(_ element: XCUIElement, seconds: TimeInterval) -> Bool {
        let gone = NSPredicate(format: "exists == false")
        return XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: element)], timeout: seconds) == .completed
    }

    private func element(in app: XCUIApplication, identifier: String) -> XCUIElement {
        app.assertForeground()
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
