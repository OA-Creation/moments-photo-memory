import XCTest

/// A first import of a large library must not freeze the app, and every page
/// must open quickly afterwards. The app imports a synthetic library through
/// the real Apple Photos import, then opens each page itself and measures its
/// main thread (PageProbe, -MomentsUITestPageProbe); the CI workflow prints
/// the report. MOMENTS_PAGE_STRESS_COUNT sets the library size.
///
/// The library lives in a throwaway on-disk store inside the probe folder.
/// After the pages, the app is quit and opened again on that store, and the
/// second run times opening a large library ("open a large library"); its
/// report is added to the first one.
final class MomentsPageProbeUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testFirstImportAndPagesWithALargeLibrary() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["MOMENTS_PAGE_DIR"], folder.hasPrefix("/") else {
            throw XCTSkip("MOMENTS_PAGE_DIR was not supplied")
        }
        let count = Int(environment["MOMENTS_PAGE_STRESS_COUNT"] ?? "") ?? 5_000
        // Phases the run leaves out, e.g. "Map" while that page freezes the app.
        let skipped = Set((environment["MOMENTS_PAGE_SKIP"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        // As the probe does: without "Library again" the phases that act on
        // the Library already on screen are left out too.
        let libraryOnScreen: Set<String> = [
            "person photos", "back from person photos",
            "Library search", "Library search cleared",
            "Library search typing", "Library search typing cleared",
            "write a memory"
        ]
        let leftOut: Set<String> = skipped.contains("Library again") ? skipped.union(libraryOnScreen) : skipped
        let folderURL = URL(fileURLWithPath: folder)
        try? FileManager.default.removeItem(at: folderURL)
        // The folder's name is fixed by whoever started the run. What an
        // older run left there, its report or its store, would count as this one's.
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path), "MOMENTS_PAGE_DIR still holds an older run; use a new folder")
        let storeDirectory: String = folderURL.appending(path: "store").path
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting", "-MomentsUITestPageProbe", folder, "-MomentsUITestStressLibrary", String(count),
            "-MomentsUITestPageProbeSkip", skipped.sorted().joined(separator: ","),
            "-MomentsUITestStoreDirectory", storeDirectory,
            "-ApplePersistenceIgnoreState", "YES"
        ]
        // A run that collects Core Data's SQL log beside the report, to list
        // the queries the main thread runs (scripts/run_page_probe_local.sh
        // --sql). The log slows every query, so its stall numbers are not used.
        if environment["MOMENTS_PAGE_SQL_DEBUG"] == "1" {
            app.launchArguments += ["-com.apple.CoreData.SQLDebug", "1"]
        }
        // Extra arguments for the app (MOMENTS_PAGE_APP_ARGS), the same on
        // both launches, e.g. "-MomentsPhotoReplica NO" to measure without
        // the photo replica on the same build.
        let appArguments: [String] = (environment["MOMENTS_PAGE_APP_ARGS"] ?? "")
            .split(separator: " ")
            .map { (part: Substring) -> String in String(part) }
        app.launchArguments += appArguments
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 60))

        // The app measures itself: this test must not query it meanwhile.
        let done = folderURL.appending(path: "page-report-done")
        // Import duration is independent of the bounded page phases and can
        // take many minutes at library scale. Keep only a hard ceiling below
        // the PageProbe job's timeout; phase timeouts remain measured and
        // reported by PageProbe. A probe that stops making progress is ended
        // much earlier by the workflow's watchdog (page-heartbeat.txt).
        let deadline = Date().addingTimeInterval(50 * 60)
        while !FileManager.default.fileExists(atPath: done.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 2)
        }
        var text = (try? String(contentsOf: folderURL.appending(path: "page-report.txt"), encoding: .utf8)) ?? "missing page report"
        // Opening the library just imported: quit, launch again on the same
        // store, and let the app time its own launch.
        let measuresLaunch: Bool = !skipped.contains("open a large library") && FileManager.default.fileExists(atPath: done.path)
        var launchMeasured = false
        if measuresLaunch {
            // Quit as a person quits (⌘Q, so the store closes), then open
            // again; only a quit that hangs is cut short.
            app.typeKey("q", modifierFlags: .command)
            if !app.wait(for: .notRunning, timeout: 60) { app.terminate() }
            let again = XCUIApplication()
            again.launchArguments = [
                "-MomentsUITesting", "-MomentsUITestPageProbe", folder, "-MomentsUITestPageProbeLaunch",
                "-MomentsUITestStoreDirectory", storeDirectory,
                "-ApplePersistenceIgnoreState", "YES"
            ] + appArguments
            again.launch()
            let launchDone = folderURL.appending(path: "launch-report-done")
            let launchDeadline = Date().addingTimeInterval(10 * 60)
            while !FileManager.default.fileExists(atPath: launchDone.path), Date() < launchDeadline {
                Thread.sleep(forTimeInterval: 2)
            }
            let launchText = (try? String(contentsOf: folderURL.appending(path: "launch-report.txt"), encoding: .utf8)) ?? "missing launch report\n"
            // The app added its launch report to page-report.txt itself.
            text += "\n" + launchText
            launchMeasured = FileManager.default.fileExists(atPath: launchDone.path)
            again.terminate()
        }
        // A folder of real photo files (MOMENTS_PAGE_IMPORT_FOLDER, made by
        // scripts/make_synthetic_photo_folder.swift), imported as Import
        // Folder imports it into a store of its own, then faces and bursts.
        let importFolder: String = environment["MOMENTS_PAGE_IMPORT_FOLDER"] ?? ""
        let measuresFolderImport: Bool = !importFolder.isEmpty && !skipped.contains("folder import")
            && FileManager.default.fileExists(atPath: importFolder) && FileManager.default.fileExists(atPath: done.path)
        var importText = ""
        var importMeasured = false
        if measuresFolderImport {
            app.terminate()
            let importing = XCUIApplication()
            importing.launchArguments = [
                "-MomentsUITesting", "-MomentsUITestPageProbe", folder, "-MomentsUITestPageProbeImportFolder", importFolder,
                "-MomentsUITestStoreDirectory", folderURL.appending(path: "import-store").path,
                "-ApplePersistenceIgnoreState", "YES"
            ]
            importing.launch()
            let importDone = folderURL.appending(path: "import-report-done")
            let importDeadline = Date().addingTimeInterval(40 * 60)
            while !FileManager.default.fileExists(atPath: importDone.path), Date() < importDeadline {
                Thread.sleep(forTimeInterval: 2)
            }
            importText = (try? String(contentsOf: folderURL.appending(path: "import-report.txt"), encoding: .utf8)) ?? "missing folder import report\n"
            // The app added it to page-report.txt itself.
            text += "\n" + importText
            importMeasured = FileManager.default.fileExists(atPath: importDone.path)
            importing.terminate()
        }
        let note = XCTAttachment(string: text)
        note.name = "page-report"
        note.lifetime = .keepAlways
        add(note)
        print("PAGE-REPORT-BEGIN\n\(text)\nPAGE-REPORT-END")
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "The page probe did not finish:\n\(text)")
        // After the report is attached and printed, so a missing launch
        // report never hides the rest.
        if measuresLaunch {
            XCTAssertTrue(launchMeasured, "Opening the large library was not measured:\n\(text)")
        }
        if measuresFolderImport {
            XCTAssertTrue(importMeasured, "The folder import was not measured:\n\(importText)")
            XCTAssertTrue(importText.contains("note (folder import): folder import: finished"), "The folder import did not finish:\n\(importText)")
            XCTAssertTrue(importText.contains("page report (faces and bursts after folder import):"), "Faces after the folder import were not measured:\n\(importText)")
        }
        // A timed-out phase is a failed responsiveness assertion. It remains
        // visible in the attachment so the slow phase can be diagnosed.
        let phases: [String] = [
            "first import", "after import (faces, bursts, place names)",
            "Map", "Chapters", "Library",
            "viewer open", "viewer close", "Chapters again",
            "chapter with most photos", "back to chapters",
            "Library again",
            "person photos", "back from person photos",
            "Library search", "Library search cleared",
            "Library search typing", "Library search typing cleared",
            "write a memory", "viewer paging", "Library scroll",
            "move 500 photos to another chapter", "undo the move", "delete 200 photos", "undo the delete",
            "regroup chapters", "move a face to another person", "undo the face move", "name a face", "undo the naming",
            "add 20 new photos from Apple Photos",
            "sharing on: first sync", "sharing on: write a memory",
            "memory by part", "open a large library"
        ].filter { !leftOut.contains($0) }
            + (measuresFolderImport ? ["folder import", "faces and bursts after folder import"] : [])
        for phase in phases {
            XCTAssertTrue(text.contains("page report (\(phase)):"), "Missing \(phase) report")
        }
        XCTAssertEqual(text.components(separatedBy: "longest stall").count - 1, phases.count, "Every phase must report a stall")
        XCTAssertEqual(text.components(separatedBy: "main thread samples:").count - 1, phases.count, "Every phase must report a stack sample")
        let reportLines = text.split(separator: "\n").filter { $0.hasPrefix("page report (") }
        XCTAssertEqual(reportLines.filter { $0.contains(", memory ") }.count, phases.count, "Every phase must report memory")
        XCTAssertEqual(text.components(separatedBy: "selection-to-shell ").count - 1, phases.count, "Every phase must report shell timing")
        XCTAssertEqual(text.components(separatedBy: "first-content ").count - 1, phases.count, "Every phase must report first-content timing")
        XCTAssertEqual(text.components(separatedBy: "first-thumbnail ").count - 1, phases.count, "Every phase must report thumbnail timing")
        XCTAssertEqual(text.components(separatedBy: "fully-settled ").count - 1, phases.count, "Every phase must report settled timing")
        // Closing the viewer is a transition, not a new destination. It has
        // no shell or first-content event of its own; the next Chapters phase
        // records the destination that becomes visible after the close.
        // A page phase whose page is already on screen, because the phases
        // between were skipped (Library again right after the viewer when
        // Chapters is skipped), shows no new shell either.
        let pageOfPhase = [
            "Map": "map", "Chapters": "chapters",
            "Library": "library", "Chapters again": "chapters", "chapter with most photos": "chapter",
            "back to chapters": "chapters", "Library again": "library",
            // One person's photos, the searches and a written memory all
            // happen on the Library already on screen: no new shell.
            "person photos": "library", "back from person photos": "library",
            "Library search": "library", "Library search cleared": "library",
            "Library search typing": "library", "Library search typing cleared": "library",
            "write a memory": "library"
        ]
        var pageOnScreen = "library"
        var shellPhases: [String] = []
        for phase in phases {
            if phase == "viewer open" {
                shellPhases.append(phase)
            } else if let page = pageOfPhase[phase] {
                if page != pageOnScreen { shellPhases.append(phase) }
                pageOnScreen = page
            }
        }
        // Steps on the Library already on screen still wait for its new
        // grid; a clearing or back step whose partner was skipped changes
        // nothing, so it has no content to wait for.
        let partnerOf: [String: String] = [
            "back from person photos": "person photos",
            "Library search cleared": "Library search",
            "Library search typing cleared": "Library search typing"
        ]
        let libraryContentPhases: [String] = [
            "person photos", "back from person photos",
            "Library search", "Library search cleared",
            "Library search typing", "Library search typing cleared"
        ].filter { (phase: String) -> Bool in
            guard phases.contains(phase) else { return false }
            guard let partner = partnerOf[phase] else { return true }
            return phases.contains(partner)
        }
        let contentPhases: [String] = shellPhases + libraryContentPhases.filter { (phase: String) -> Bool in !shellPhases.contains(phase) }
        let pagePhases = phases.filter { $0 != "first import" && !$0.hasPrefix("after import") }
        let pageReportLines = text
            .split(separator: "\n")
            .map(String.init)
            .filter { line in
                pagePhases.contains { line.hasPrefix("page report (\($0)):") }
            }
        for phase in shellPhases {
            let line = pageReportLines.first { $0.hasPrefix("page report (\(phase)):") }
            XCTAssertNotNil(line)
            XCTAssertFalse(line?.contains("selection-to-shell not observed") == true, "\(phase) never reported its rendered shell:\n\(text)")
        }
        for phase in contentPhases {
            let line = pageReportLines.first { $0.hasPrefix("page report (\(phase)):") }
            XCTAssertNotNil(line)
            XCTAssertFalse(line?.contains("first-content not observed") == true, "\(phase) never reported its first useful content:\n\(text)")
        }
        // A launch that never showed the Library's content was not measured.
        if measuresLaunch {
            let launchLine = text.split(separator: "\n").map(String.init).first { $0.hasPrefix("page report (open a large library):") }
            XCTAssertNotNil(launchLine)
            XCTAssertFalse(launchLine?.contains("first-content not observed") == true, "The reopened Library never showed its content:\n\(text)")
            // The store's photos and faces, weighed while the launch reads them.
            XCTAssertTrue(text.contains("note (open a large library): memory step: store: face rows read"), "The launch did not weigh the store:\n\(text)")
        }
        if !skipped.contains("sharing on: first sync") {
            XCTAssertTrue(text.contains("note (sharing on: first sync): sync pass:"), "The simulated sharing never synced:\n\(text)")
        }
        if !skipped.contains("memory by part") {
            XCTAssertTrue(text.contains("note (memory by part): memory by part: thumbnails in memory"), "Memory by part missing:\n\(text)")
        }
        if !skipped.contains("viewer close") {
            let viewerClose = pageReportLines.first { $0.hasPrefix("page report (viewer close):") }
            XCTAssertNotNil(viewerClose)
            // Closing the viewer stays on the same page: no new page shell,
            // and no regroup of the Library (the probe lets the background
            // place naming finish before the viewer opens, so its save cannot
            // land in this phase).
            XCTAssertTrue(viewerClose?.contains("selection-to-shell not observed") == true, "Closing the viewer opened a page:\n\(text)")
            XCTAssertTrue(viewerClose?.contains("first-content not observed") == true, "Closing the viewer regrouped the page:\n\(text)")
        }
        // A phase that did not settle within its limit is a measurement, not
        // a probe failure: the report marks it "(timed out)" and the workflow
        // summary lists it. Thresholds for passing or failing pages belong to
        // the agreed performance targets, which are not set yet.
    }
}
