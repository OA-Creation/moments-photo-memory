import XCTest

/// First-launch welcome screens (C1–C3) and status notices (C6, C7, C11)
/// across all eight synthetic `DemoScenario` states.
final class WelcomeStatusUITests: PhoneUITestCase {
    func testSignedOutShowsWelcomeCardWithOneStepGuide() {
        launch(scenario: "signedOut")
        expect("welcome.signIn", "signed-out phone did not show the welcome screen")
        expect("welcome.signIn.guide", "welcome screen is missing the one-step iCloud sign-in guidance card")
        XCTAssertNil(find("welcome.openSettings", timeout: 1), "signed-out welcome card must not show a misleading Open Settings button")
        XCTAssertNil(find("status.offline", timeout: 1), "signed-out screen should not show offline notice")
        XCTAssertNil(find("status.syncing", timeout: 1), "signed-out screen should not show syncing notice")
        XCTAssertNil(find("status.updateNeeded", timeout: 1), "signed-out screen should not show update notice")
    }

    func testNotSharedAndEmptyChaptersStates() {
        launch(scenario: "notShared")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.noShared", "notShared should show the No shared chapters yet screen")
        XCTAssertNil(find("chapters.joining", timeout: 1), "notShared should not show the joining banner")
        XCTAssertNil(find("status.offline", timeout: 1), "notShared should not show offline notice")

        app.terminate()
        launch(scenario: "empty")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        XCTAssertNil(find("chapters.noShared", timeout: 2), "joined empty library should not show the no-shared screen")
        XCTAssertNil(find("chapters.joining", timeout: 1), "joined empty library should not show the joining banner")
        XCTAssertNil(find("status.syncing", timeout: 1), "joined empty library should stay quiet")
    }

    func testJoiningShowsBannerAndSyncNoticeTogether() {
        launch(scenario: "joining")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        let joining: XCUIElement = expect("chapters.joining", "joining scenario should show the joining banner")
        let syncing: XCUIElement = expect("status.syncing", "joining scenario should also show the syncing notice")
        expect("chapters.card", "joining scenario should show arriving chapter cards")
        XCTAssertLessThan(joining.frame.minY, syncing.frame.minY, "joining banner should appear above the syncing notice")
    }

    func testThreeChaptersIsQuietWithoutStatusNotices() {
        launch(scenario: "threeChapters")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.card", "threeChapters should show shared chapters")
        XCTAssertNil(find("status.offline", timeout: 1), "online synced state should not show offline notice")
        XCTAssertNil(find("status.syncing", timeout: 1), "up-to-date state should not show syncing notice")
        XCTAssertNil(find("status.updateNeeded", timeout: 1), "up-to-date state should not show update notice")
    }

    func testOfflineShowsNoticeAndUnsentMemoryMark() {
        launch(scenario: "offline", open: "memory/demo-memory-D0031-me")
        expect("status.offline", "offline scenario should show the offline notice")
        expect("writing.memory.opened", "deep link should open the unsent memory")
        let unsentMark: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Not synced yet"))
            .firstMatch
        XCTAssertTrue(unsentMark.waitForExistence(timeout: timeout), "unsent memory should show Not synced yet")
        XCTAssertNil(find("status.syncing", timeout: 1), "offline state should hide the syncing notice")
    }

    func testSyncingShowsProgressNotice() {
        launch(scenario: "syncing")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("status.syncing", "syncing scenario should show the syncing notice")
        XCTAssertTrue(app.progressIndicators.firstMatch.waitForExistence(timeout: timeout), "syncing notice should show a progress bar")
        XCTAssertNil(find("status.offline", timeout: 1), "syncing state should not show offline notice")
        XCTAssertNil(find("status.updateNeeded", timeout: 1), "syncing state should not show update notice")
    }

    func testIndeterminateInitialSyncShowsCopyWithoutProgressIndicator() {
        launch(scenario: "threeChapters", more: ["-MomentsPhoneDebugInitialSync"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("status.syncing", "indeterminate initial sync should show the syncing notice")
        let label: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Syncing your memories"))
            .firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: timeout), "indeterminate syncing notice should show Syncing your memories copy")
        XCTAssertEqual(app.progressIndicators.count, 0, "indeterminate syncing notice must not show a system spinner or empty linear progress bar")
        XCTAssertNil(find("status.offline", timeout: 1), "indeterminate syncing state should not show offline notice")
        XCTAssertNil(find("status.updateNeeded", timeout: 1), "indeterminate syncing state should not show update notice")
    }

    func testNoSharedChaptersMountsIndeterminateInitialSyncNotice() {
        launch(scenario: "notShared", more: ["-MomentsPhoneDebugInitialSync"])
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("chapters.noShared", "notShared scenario should show NoSharedChaptersView")
        expect("status.syncing", "NoSharedChaptersView must mount StatusNoticeStack during initial own-zone sync")
        let label: XCUIElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Syncing your memories"))
            .firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: timeout), "empty-library initial sync should show Syncing your memories copy")
        XCTAssertEqual(app.progressIndicators.count, 0, "empty-library indeterminate syncing notice must not show a spinner or empty track")
    }

    func testUpdateNeededShowsCardWithActionAndKeepsChaptersReadable() {
        launch(scenario: "updateNeeded")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        expect("status.updateNeeded", "updateNeeded scenario should show the update card")
        let updateButton: XCUIElement = expect("status.updateNeeded.action", "update card is missing the Update in TestFlight button")
        XCTAssertTrue(updateButton.isEnabled, "Update in TestFlight button should be enabled")
        expect("chapters.card", "chapters should remain readable when an update is needed")
        XCTAssertTrue(expect("settings.open", "settings button should remain available").isHittable, "update card should not cover the navigation bar")
        XCTAssertNil(find("status.syncing", timeout: 1), "updateNeeded should stop the syncing notice")
    }

    func testNoSharedEmptyStateOffersGoToSharingSettings() {
        launch(scenario: "notShared", language: "zh-Hans")
        XCTAssertTrue(openTab("tab.chapters"), "the tab bar has no Chapters tab")
        _ = expect("chapters.noShared", "notShared scenario should show NoSharedChaptersView")

        let updatedGuide = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '这台 iPhone'")).firstMatch
        XCTAssertTrue(updatedGuide.waitForExistence(timeout: timeout), "NoSharedChaptersView should show updated Mac-or-iPhone guidance copy")

        let goButton = expect("chapters.noShared.openSharingSettings", "Go to sharing settings button is missing")
        XCTAssertTrue(goButton.label.contains("前往共享设置"), "expected zh-Hans button title, got: \(goButton.label)")
        goButton.tap()

        _ = expect("settings.sharing.page", "tapping Go to sharing settings did not open Settings › Sharing subpage")
    }
}
