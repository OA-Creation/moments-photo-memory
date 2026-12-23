import XCTest

/// Verifies Mac partner private chapter naming (PS-6-Mac):
/// - Partner sees "只给自己改名…" on a received shared chapter's context menu and More menu
/// - Native sheet shows text field, grey real-name line ("Lin取的名字：…"), and "恢复原名" only once an alias exists
/// - Saving updates card and cover titles and displays the grey real-name line; restoring reverts cleanly
/// - Owner never sees the "只给自己改名…" menu item
final class MomentsPrivateChapterNameUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPartnerRenamesSharedChapterShowsGreyLineAndRestoresOriginalName() {
        let app = launchChapters(
            language: "zh-Hans",
            locale: "zh_CN",
            extraArguments: [
                "-MomentsUITestPartnerSharedChapter", "journeyA",
                "-moments.people.partnerName", "Lin",
            ]
        )

        let card = element(app, "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: 25), "Missing journeyA card")
        let cardName = element(app, "trips.card.name.journeyA")
        XCTAssertTrue(cardName.waitForExistence(timeout: timeout), "Missing card name")
        let originalName = shownText(cardName)
        XCTAssertFalse(originalName.isEmpty)
        XCTAssertFalse(element(app, "trips.card.realName.journeyA").exists, "Grey line must not show before aliasing")

        // Open sheet from the chapter card context menu.
        card.rightClick()
        let cardRenameItem = app.menuItems["只给自己改名…"].firstMatch
        XCTAssertTrue(cardRenameItem.waitForExistence(timeout: 8), "Partner must see 只给自己改名… in chapter card context menu")
        cardRenameItem.click()

        let sheet = element(app, "privateChapterName.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Private chapter name sheet did not open")
        let field = element(sheet, "privateChapterName.field")
        XCTAssertTrue(field.waitForExistence(timeout: 8), "Missing text field")
        let sheetGreyLine = element(sheet, "privateChapterName.greyLine")
        XCTAssertTrue(sheetGreyLine.waitForExistence(timeout: 8), "Missing grey real-name line in sheet")
        XCTAssertTrue(shownText(sheetGreyLine).contains("Lin") && shownText(sheetGreyLine).contains(originalName),
                      "Unexpected grey line: \(shownText(sheetGreyLine))")
        XCTAssertFalse(element(sheet, "privateChapterName.restore").exists, "Restore button must be hidden before an alias exists")

        // Enter a private alias and save.
        field.click()
        field.typeKey("a", modifierFlags: .command)
        let alias = "我们的秋日私藏"
        field.typeText(alias)
        let saveButton = element(sheet, "privateChapterName.save")
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        saveButton.click()
        XCTAssertTrue(waitUntilGone(sheet, timeout: 8), "Sheet did not dismiss after saving")

        // Card updates to the private alias with the grey real-name line underneath.
        XCTAssertTrue(waitForText(cardName, equals: alias, timeout: 8), "Card title did not update to alias (got: \(shownText(cardName)))")
        let cardGreyLine = element(app, "trips.card.realName.journeyA")
        XCTAssertTrue(cardGreyLine.waitForExistence(timeout: 8), "Grey real-name line missing on aliased chapter card")
        XCTAssertTrue(shownText(cardGreyLine).contains("Lin") && shownText(cardGreyLine).contains(originalName),
                      "Unexpected card grey line: \(shownText(cardGreyLine))")
        Thread.sleep(forTimeInterval: 0.5)
        capture(app.windows.firstMatch, "ps6-mac-card-aliased-zh-light")

        // Open chapter and verify cover title + grey line.
        card.click()
        let coverName = element(app, "trips.cover.name.journeyA")
        XCTAssertTrue(coverName.waitForExistence(timeout: timeout), "Missing cover title")
        XCTAssertEqual(shownText(coverName), alias, "Cover title must display private alias")
        let coverGreyLine = element(app, "trips.cover.realName.journeyA")
        XCTAssertTrue(coverGreyLine.waitForExistence(timeout: 8), "Missing cover grey real-name line")
        XCTAssertTrue(shownText(coverGreyLine).contains("Lin") && shownText(coverGreyLine).contains(originalName))
        Thread.sleep(forTimeInterval: 0.6)
        capture(app.windows.firstMatch, "ps6-mac-cover-aliased-zh-light")

        // Open from the chapter More menu, verify Restore button is visible, and restore original name.
        let moreButton = element(app, "trips.more")
        XCTAssertTrue(moreButton.waitForExistence(timeout: timeout), "Missing chapter More menu")
        moreButton.click()
        let moreRename = app.menuItems["只给自己改名…"].firstMatch
        XCTAssertTrue(moreRename.waitForExistence(timeout: 8), "Partner must see 只给自己改名… in More menu")
        moreRename.click()

        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Sheet did not open from More menu")
        let restoreButton = element(sheet, "privateChapterName.restore")
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 8), "Restore original name button must appear once aliased")
        Thread.sleep(forTimeInterval: 0.5)
        capture(app.windows.firstMatch, "ps6-mac-sheet-restore-zh-light")

        restoreButton.click()
        XCTAssertTrue(waitUntilGone(sheet, timeout: 8), "Sheet did not dismiss after restore")
        XCTAssertTrue(waitForText(coverName, equals: originalName, timeout: 8), "Cover title did not restore (got: \(shownText(coverName)))")
        XCTAssertTrue(waitUntilGone(coverGreyLine, timeout: 6), "Cover grey line must disappear after restore")
    }

    func testOwnerNeverSeesRenameForMeMenuItem() {
        let app = launchChapters(
            language: "zh-Hans",
            locale: "zh_CN",
            extraArguments: ["-MomentsUITestSharedChapter", "journeyA"]
        )

        let card = element(app, "trips.card.journeyA")
        XCTAssertTrue(card.waitForExistence(timeout: 25), "Missing journeyA card")
        card.click()
        let moreButton = element(app, "trips.more")
        XCTAssertTrue(moreButton.waitForExistence(timeout: timeout), "Missing chapter More menu")
        moreButton.click()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertFalse(app.menuItems["只给自己改名…"].exists, "Owner must never see 只给自己改名… in More menu")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// The viewer says who can see a photo of a shared chapter, why, and
    /// leads to that chapter; without sharing it says nothing.
    func testViewerSaysWhoCanSeeASharedPhoto() {
        let sharing = ["-MomentsUITestPartnerSharedChapter", "journeyA", "-MomentsUITestPhotoAudience"]
        let app = launchChapters(language: "zh-Hans", locale: "zh_CN", extraArguments: sharing, opensChapters: false)
        element(app, "library.photo.D0003").doubleClick()
        let line = element(app, "viewer.audience")
        XCTAssertTrue(line.waitForExistence(timeout: timeout), "No line under the chapter")
        XCTAssertEqual(line.label, "你们俩都看得到")
        line.click()
        let open = element(app, "viewer.audience.openChapter")
        XCTAssertTrue(open.waitForExistence(timeout: timeout), "The explanation did not open")
        open.click()
        XCTAssertTrue(element(app, "trips.more").waitForExistence(timeout: timeout), "The chapter did not open")

        app.terminate()
        let alone = launchChapters(language: "zh-Hans", locale: "zh_CN", extraArguments: [], opensChapters: false)
        element(alone, "library.photo.D0003").doubleClick()
        XCTAssertTrue(element(alone, "viewer.trip").waitForExistence(timeout: timeout), "The viewer did not open")
        XCTAssertFalse(element(alone, "viewer.audience").waitForExistence(timeout: 2), "Nothing is shared")
    }

    private func launchChapters(language: String, locale: String, extraArguments: [String], opensChapters: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MomentsUITesting",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
        ] + extraArguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout))
        app.assertForeground()
        guard opensChapters else {
            app.openMomentsLibrary(timeout: timeout)
            XCTAssertTrue(element(app, "library.photo.D0003").waitForExistence(timeout: 25), "Missing a photo of journeyA")
            return app
        }
        let trips = element(app, "sidebar.trips")
        XCTAssertTrue(trips.waitForExistence(timeout: timeout), "Missing sidebar.trips")
        trips.click()
        return app
    }

    private func element(_ root: XCUIElement, _ id: String) -> XCUIElement {
        root.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func shownText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func waitForText(_ element: XCUIElement, equals expected: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if shownText(element) == expected { return true }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return shownText(element) == expected
    }

    private func capture(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
