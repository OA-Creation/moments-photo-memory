import XCTest

/// Verifies the Mac Year Recap PDF sheet entry button, live spread preview, options, and cancel flow (Batch 5 PR R3).
final class MomentsChaptersRecapPDFUITests: XCTestCase {
    private let timeout: TimeInterval = 15

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testYearRecapOpensPDFSheetAndCancelsInChinese() {
        verifyPicker(small: false)
    }

    func testAnnualAlbumPickerInSmallWindow() {
        verifyPicker(small: true)
    }

    func testWholeBookCanBeLookedThrough() {
        lookThroughBook(small: false)
    }

    func testWholeBookInSmallWindow() {
        lookThroughBook(small: true)
    }

    private func lookThroughBook(small: Bool) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN",
        ]
        if small { app.launchArguments.append("-MomentsUITestSmallWindow") }
        app.launch()
        app.activate()
        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout))
        trips.click()
        let modeControl = element(app, "trips.mode")
        XCTAssertTrue(modeControl.waitForExistence(timeout: 25))
        segment(in: modeControl, id: "trips.mode.recap", index: 1).click()
        let exportButton = element(app, "recap.exportPDF")
        XCTAssertTrue(exportButton.waitForExistence(timeout: timeout))
        exportButton.click()
        let next = element(app, "recapPDF.next")
        XCTAssertTrue(next.waitForExistence(timeout: timeout))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: next)
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: timeout), .completed)
        next.click()

        let name = element(app, "recapPDF.spreadName")
        XCTAssertTrue(name.waitForExistence(timeout: timeout))
        XCTAssertEqual(text(name), "封面 · 第 1 页")
        XCTAssertFalse(element(app, "recapPDF.previousPage").isEnabled)
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, small ? "album-book-cover-small-zh" : "album-book-cover-zh")
        element(app, "recapPDF.nextPage").click()
        XCTAssertTrue(text(name).hasSuffix("第 2–3 页"), text(name))
        XCTAssertTrue(element(app, "recapPDF.nextPage").isEnabled)
        app.typeKey(.rightArrow, modifierFlags: [])
        // The key may be handled a moment after `typeKey` returns.
        let turned = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in !text(name).hasSuffix("第 2–3 页") }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [turned], timeout: 5), .completed, text(name))
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, small ? "album-book-month-small-zh" : "album-book-month-zh")
        // Select a page, change it, and put it back.
        element(app, "recapPDF.page").click()
        let restore = element(app, "recapPDF.restorePage")
        XCTAssertTrue(restore.waitForExistence(timeout: timeout))
        XCTAssertFalse(element(app, "recapPDF.year").exists)
        XCTAssertFalse(restore.isEnabled)
        capture(app, small ? "album-page-small-zh" : "album-page-zh")
        let layout = element(app, "recapPDF.layout.1")
        if layout.exists {
            layout.click()
        } else {
            element(app, "recapPDF.wordless").click()
        }
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: restore)
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: timeout), .completed)
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, small ? "album-page-changed-small-zh" : "album-page-changed-zh")
        restore.click()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == false"), object: restore)
        XCTAssertEqual(XCTWaiter().wait(for: [restored], timeout: timeout), .completed)
        let swap = element(app, "recapPDF.swap")
        if swap.exists {
            swap.click()
            XCTAssertTrue(element(app, "recapPDF.candidate").waitForExistence(timeout: timeout))
            // The first photo of January has a memory.
            let words = element(app, "recapPDF.swapWords")
            XCTAssertTrue(words.exists)
            XCTAssertEqual(text(words), "原来那张的字也离开这一页，在 Moments 里还在。")
            Thread.sleep(forTimeInterval: 0.8)
            capture(app, small ? "album-swap-small-zh" : "album-swap-zh")
            element(app, "recapPDF.swapBack").click()
        }
        element(app, "recapPDF.pageDone").click()
        XCTAssertTrue(element(app, "recapPDF.year").waitForExistence(timeout: timeout))
        element(app, "recapPDF.spread.0").click()
        XCTAssertEqual(text(name), "封面 · 第 1 页")
        XCTAssertTrue(element(app, "recapPDF.export").isHittable)
        XCTAssertTrue(element(app, "recapPDF.pageSize").isHittable)
        element(app, "recapPDF.cancel").click()
        XCTAssertTrue(waitUntilGone(element(app, "recapPDF.sheet"), timeout: 6))
    }

    private func text(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    private func verifyPicker(small: Bool) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN",
        ]
        if small { app.launchArguments.append("-MomentsUITestSmallWindow") }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()

        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()
        XCTAssertTrue(element(app, "trips.card.journeyA").waitForExistence(timeout: 25), "Missing journeyA card on Chapters shelf")

        let modeControl = element(app, "trips.mode")
        XCTAssertTrue(modeControl.waitForExistence(timeout: timeout), "Missing Shelf | Recap switch")
        let recapSegment = segment(in: modeControl, id: "trips.mode.recap", index: 1)
        XCTAssertTrue(recapSegment.waitForExistence(timeout: timeout), "Missing Recap segment")
        recapSegment.click()

        XCTAssertTrue(element(app, "recap.heading").waitForExistence(timeout: timeout), "Missing recap heading")
        let exportButton = element(app, "recap.exportPDF")
        XCTAssertTrue(exportButton.waitForExistence(timeout: timeout), "Missing Save Year as Memory Book PDF button")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "r3-recap-entry-zh")

        exportButton.click()

        let sheet = element(app, "recapPDF.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: timeout), "Missing Year Recap PDF sheet")
        XCTAssertTrue(element(app, "recapPDF.scope").waitForExistence(timeout: timeout))
        let checked = element(app, "recapPDF.checked")
        XCTAssertTrue(checked.waitForExistence(timeout: timeout))
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, small ? "album-A3-picker-small-zh" : "album-A3-picker-zh")
        checked.click()
        let unchecked = element(app, "recapPDF.unchecked")
        XCTAssertTrue(unchecked.waitForExistence(timeout: timeout))
        element(app, "recapPDF.cancel").click()
        XCTAssertTrue(waitUntilGone(sheet, timeout: 6))
        exportButton.click()
        XCTAssertTrue(unchecked.waitForExistence(timeout: timeout))
        element(app, "recapPDF.reset").click()
        XCTAssertTrue(checked.waitForExistence(timeout: timeout))
        let change = element(app, "recapPDF.changeCover")
        XCTAssertTrue(change.waitForExistence(timeout: timeout))
        change.click()
        checked.click()
        let next = element(app, "recapPDF.next")
        XCTAssertTrue(next.waitForExistence(timeout: timeout))
        next.click()
        XCTAssertFalse(element(app, "recapPDF.scope").exists)
        XCTAssertTrue(element(app, "recapPDF.nextPage").waitForExistence(timeout: timeout), "The whole book was not laid out")
        XCTAssertTrue(element(app, "recapPDF.year").waitForExistence(timeout: timeout), "Missing year picker")
        XCTAssertTrue(element(app, "recapPDF.partnerToggle").waitForExistence(timeout: timeout), "Missing partner toggle")
        XCTAssertTrue(element(app, "recapPDF.footprintsToggle").waitForExistence(timeout: timeout), "Missing footprints toggle")
        XCTAssertTrue(element(app, "recapPDF.pageSize").waitForExistence(timeout: timeout), "Missing page size picker")
        XCTAssertTrue(element(app, "recapPDF.privacyNote").waitForExistence(timeout: timeout), "Missing privacy note")
        XCTAssertTrue(element(app, "recapPDF.estimate").waitForExistence(timeout: timeout), "Missing estimated file size")
        XCTAssertTrue(element(app, "recapPDF.export").waitForExistence(timeout: timeout), "Missing Save PDF button")
        Thread.sleep(forTimeInterval: 0.8)
        capture(app, "r3-pdf-sheet-zh")

        element(app, "recapPDF.back").click()
        XCTAssertTrue(change.waitForExistence(timeout: timeout))
        element(app, "recapPDF.reset").click()
        let cancelButton = element(app, "recapPDF.cancel")
        XCTAssertTrue(cancelButton.waitForExistence(timeout: timeout), "Missing Cancel button")
        cancelButton.click()
        XCTAssertTrue(waitUntilGone(sheet, timeout: 6), "Year Recap PDF sheet should dismiss on Cancel")
    }

    private func segment(in modeControl: XCUIElement, id: String, index: Int) -> XCUIElement {
        let byIdentifier = modeControl.radioButtons.matching(identifier: id).firstMatch
        if byIdentifier.exists { return byIdentifier }
        return modeControl.radioButtons.element(boundBy: index)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
