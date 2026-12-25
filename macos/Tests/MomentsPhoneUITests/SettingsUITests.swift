import XCTest

/// Settings (mock-up A7, packages U7 and S5): partner and sync rows, AI toggle
/// and model row, version, and the Send Diagnostics preview and failure handling.
final class SettingsUITests: PhoneUITestCase {
    func testSettingsShowsPartnerSyncAndAbout() {
        launch()
        expect("settings.open", "the settings button is missing").tap()

        let settings: XCUIElement = expect("settings", "settings did not open")
        let partner: XCUIElement = expect("settings.partner", "the partner row is missing")
        let partnerReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS '3' AND label CONTAINS 'Joined'"),
            object: partner
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [partnerReady], timeout: timeout),
            .completed,
            "expected 3 shared chapters and Joined badge in partner row, got: \(partner.label)"
        )

        let sync: XCUIElement = expect("settings.sync", "the sync row is missing")
        let syncReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'Up to date'"),
            object: sync
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [syncReady], timeout: timeout),
            .completed,
            "expected up-to-date status in sync row, got: \(sync.label)"
        )

        _ = expect("settings.ai-enabled", "the AI organize toggle is missing")
        _ = expect("settings.ai-model", "the AI model row is missing")

        // Product #33 iOS: manual media cache picker moved off the main screen into automatic management.
        XCTAssertNil(
            find("sharing.cache-budget-picker", timeout: 0.5),
            "media cache limit picker should no longer appear on the main Settings screen"
        )

        // Product #38: calm iCloud backup note and one-tap Save Memories as Text action.
        let exportRow: XCUIElement = scrollToElement("settings.export-memories", message: "Save Memories as Text row is missing")
        XCTAssertTrue(exportRow.exists, "Save Memories as Text row should exist")
        _ = scrollToElement("settings.icloud-backup-note", message: "calm iCloud automatic backup note is missing")

        _ = scrollToElement("settings.version", message: "the version row is missing")
        _ = scrollToElement("settings.sendDiagnostics", message: "the Send Diagnostics row is missing")

        expect("settings.close", "the close button is missing").tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: timeout), "close did not dismiss settings")
    }

    func testSendDiagnosticsShowsPreviewAndSurvivesFailedSend() {
        launch(scenario: "offline", more: ["-MomentsFeedbackHostForTesting", "diagnostics.invalid"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let sync: XCUIElement = expect("settings.sync", "the sync row is missing")
        let offlineReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'No connection'"),
            object: sync
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [offlineReady], timeout: timeout),
            .completed,
            "expected offline status in sync row, got: \(sync.label)"
        )

        let openDiagnostics: XCUIElement = scrollToElement("settings.sendDiagnostics", message: "the Send Diagnostics row is missing")
        openDiagnostics.tap()

        let sheet: XCUIElement = expect("diagnostics.send-sheet", "Send Diagnostics page did not push")
        XCTAssertTrue(
            app.navigationBars["Send Diagnostics"].waitForExistence(timeout: timeout),
            "Send Diagnostics should push as a second-level page with a system navigation bar"
        )
        let preview: XCUIElement = expect("diagnostics.preview", "no diagnostics preview")
        let text: String = (preview.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? preview.label
        XCTAssertTrue(text.contains("Moments diagnostics"), "unexpected diagnostics preview: \(text)")
        XCTAssertTrue(text.contains("iOS:"), "diagnostics preview missing iOS platform line: \(text)")
        XCTAssertTrue(text.contains("sync:"), "diagnostics preview missing sync section: \(text)")
        _ = expect("diagnostics.save-file", "Save as File button is missing")

        let sendButton: XCUIElement = expect("diagnostics.send", "Send button is missing")
        if !sendButton.isHittable { app.swipeUp() }
        sendButton.tap()

        _ = expect("diagnostics.send-failed", "sending to an unreachable host did not show failure", timeout: 40)
        XCTAssertTrue(preview.exists, "diagnostics preview disappeared after a failed send")
        XCTAssertTrue(sendButton.exists, "retry button missing after a failed send")

        app.navigationBars["Send Diagnostics"].buttons.firstMatch.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: timeout), "back button did not pop Send Diagnostics page")
        XCTAssertTrue(
            app.navigationBars["Settings"].waitForExistence(timeout: timeout),
            "popping Send Diagnostics did not return to Settings"
        )
    }

    func testSettingsKeepsLanguageTranslationControlsAndFaultAccessibility() {
        launch(scenario: "updateNeeded")
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        // Tech #39: problem/fault sync row stays accessible as a container.
        let syncFault: XCUIElement = expect("settings.sync", "the sync problem row is missing")
        XCTAssertTrue(syncFault.exists)

        // Language section shipped in #658 stays intact (auto-translate toggle + engine picker).
        _ = scrollToElement("settings.language", message: "Language row is missing")
        _ = scrollToElement("settings.language.autoTranslate", message: "Auto-translate toggle is missing")
        _ = scrollToElement("settings.language.engine.apple", message: "Apple offline translation option is missing")
        _ = scrollToElement("settings.language.engine.cloudAI", message: "My AI translation option is missing")
    }

    /// The German name of Apple's translation takes two lines; the second one
    /// starts where the first does, as in the rows around it.
    func testALongTranslationNameStaysAtTheLeft() throws {
        let appearance: XCUIDevice.Appearance = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = .light
        defer { XCUIDevice.shared.appearance = appearance }
        launch(language: "de", more: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXL"])
        expect("settings.open", "the settings button is missing").tap()
        let row: XCUIElement = scrollToElement("settings.language.engine.apple", message: "Apple offline translation option is missing")
        if row.frame.maxY > app.frame.maxY - 60 { app.swipeUp(velocity: .slow) }
        settle(0.5)
        XCTAssertGreaterThan(row.frame.height, 50, "The name fits on one line, so this shows nothing")
        let shot: XCUIScreenshot = row.screenshot()
        // Past the circle in front of the name (20 pt and 12 pt of space).
        let first: CGFloat = try XCTUnwrap(leftmostInk(in: shot, rows: 0.1...0.45, from: 28))
        let last: CGFloat = try XCTUnwrap(leftmostInk(in: shot, rows: 0.55...0.9, from: 28))
        XCTAssertEqual(first, last, accuracy: 4, "The lines of the name do not start at the same place")
    }

    /// Where the first dark pixel lies, in points, in a band of a light picture.
    private func leftmostInk(in shot: XCUIScreenshot, rows: ClosedRange<CGFloat>, from start: CGFloat) -> CGFloat? {
        guard let image: CGImage = shot.image.cgImage else { return nil }
        let width: Int = image.width, height: Int = image.height
        let scale: CGFloat = shot.image.scale
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let gray = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let band: Range<Int> = Int(CGFloat(height) * rows.lowerBound)..<Int(CGFloat(height) * rows.upperBound)
        for x in Int(start * scale)..<width where band.contains(where: { (y: Int) -> Bool in gray[y * width + x] < 128 }) {
            return CGFloat(x) / scale
        }
        return nil
    }

    func testSettingsWeatherDefaultsOnShowsPrivacyNoteTogglesOffAndRespectsKillSwitch() {
        // 1. Default ON (without kill switch): switch is ON and calm privacy note is visible.
        launch(weatherKillSwitch: false)
        expect("settings.open", "the settings button is missing").tap()
        let settings: XCUIElement = expect("settings", "settings did not open")

        let toggle: XCUIElement = scrollToElement("settings.weather.enabled", message: "Weather toggle is missing")
        let toggleSwitch: XCUIElement = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        XCTAssertEqual(toggleSwitch.value as? String, "1", "Weather toggle should default to ON")

        let note: XCUIElement = scrollToElement("settings.weather.note", message: "Weather privacy note is missing")
        XCTAssertTrue(
            note.label.contains("rough location (about 10 km)") && note.label.contains("Apple"),
            "Unexpected weather privacy note: \(note.label)"
        )

        // 2. Toggle OFF, dismiss and reopen Settings -> stays OFF on this device.
        toggleSwitch.tap()
        let turnedOff = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == '0'"),
            object: toggleSwitch
        )
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOff], timeout: 5), .completed, "Weather toggle did not turn OFF")

        expect("settings.close", "the close button is missing").tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: timeout), "close did not dismiss settings")

        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not reopen")
        let reopenedToggle: XCUIElement = scrollToElement("settings.weather.enabled", message: "Weather toggle is missing after reopen")
        let reopenedSwitch: XCUIElement = reopenedToggle.switches.firstMatch.exists ? reopenedToggle.switches.firstMatch : reopenedToggle
        XCTAssertEqual(reopenedSwitch.value as? String, "0", "Weather OFF state must persist across reopening Settings")

        // 3. Kill switch (-MomentsWeather NO) forces OFF even on a fresh launch.
        launch(weatherKillSwitch: true)
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open under kill switch")
        let killedToggle: XCUIElement = scrollToElement("settings.weather.enabled", message: "Weather toggle missing under kill switch")
        let killedSwitch: XCUIElement = killedToggle.switches.firstMatch.exists ? killedToggle.switches.firstMatch : killedToggle
        XCTAssertEqual(killedSwitch.value as? String, "0", "Weather kill switch -MomentsWeather NO must force OFF")
    }

    func testSettingsPersonBindingsHiddenWhenDailyCirclesFlagIsOff() {
        launch(more: ["-MomentsDailyCircles", "NO", "-MomentsPhoneUITestPersonBindings"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let list: XCUIElement = app.collectionViews["settings"].firstMatch
        let scrollTarget: XCUIElement = list.exists ? list : app
        for _ in 0..<4 {
            XCTAssertNil(
                find("settings.personBindings", timeout: 0.5),
                "Memories & Daily › Who photos auto-send to must stay hidden while DailyCirclesFlag is off"
            )
            scrollTarget.swipeUp()
        }
        XCTAssertNil(
            find("settings.personBindings", timeout: 0.5),
            "Memories & Daily › Who photos auto-send to must stay hidden while DailyCirclesFlag is off"
        )
    }

    func testSettingsPersonBindingsGroupsAutoSendAddAndSwipeUnbind() {
        launch(more: ["-MomentsPhoneUITestPersonBindings"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let entryRow: XCUIElement = scrollToElement(
            "settings.personBindings",
            message: "Memories & Daily › Who photos auto-send to row is missing"
        )
        entryRow.tap()

        _ = expect("settings.personBindings.page", "person bindings settings page did not push")

        // Partner group: auto-send switch starts ON and toggles OFF.
        let partnerRow: XCUIElement = expect("settings.personBindings.row.demo-person-alex", "partner binding row is missing")
        XCTAssertTrue(partnerRow.exists)
        let autoSendElement: XCUIElement = expect("settings.personBindings.autoSend.demo-person-alex", "partner auto-send switch is missing")
        let autoSendSwitch: XCUIElement = autoSendElement.switches.firstMatch.exists ? autoSendElement.switches.firstMatch : autoSendElement
        XCTAssertEqual(autoSendSwitch.value as? String, "1", "seeded partner binding should start with auto-send ON")
        autoSendSwitch.tap()
        let turnedOff = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == '0'"),
            object: autoSendSwitch
        )
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOff], timeout: 5), .completed, "partner auto-send switch did not turn OFF")

        // Other people group: full-width left drag must reveal Unbind without triggering full-swipe deletion.
        let friendRow: XCUIElement = expect("settings.personBindings.row.demo-person-sam", "other-person binding row is missing")
        let dragStart = friendRow.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let dragEnd = friendRow.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        let unbindButton: XCUIElement = expect(
            "settings.personBindings.unbind.demo-person-sam",
            "full-width left drag must reveal the explicit Unbind confirmation button without deleting on full swipe"
        )
        XCTAssertTrue(friendRow.exists, "full-width left drag must not delete Sam's binding before tapping Unbind")
        unbindButton.tap()
        XCTAssertTrue(
            friendRow.waitForNonExistence(timeout: timeout),
            "tapping Unbind did not remove Sam's binding row"
        )

        // Local-only privacy note is present.
        let privacyNote: XCUIElement = scrollToElement(
            "settings.personBindings.privacyNote",
            message: "local-only privacy note is missing",
            listIdentifier: "settings.personBindings.page"
        )
        XCTAssertTrue(privacyNote.exists)

        // Add a new binding for Robin -> Family (and ensure Me is never offered).
        let addRow: XCUIElement = expect("settings.personBindings.add", "Add person binding row is missing")
        addRow.tap()
        _ = expect("settings.personBindings.editor", "binding editor did not push")
        XCTAssertNil(
            find("settings.personBindings.pickPerson.demo-person-me", timeout: 0.5),
            "Me must never be offered in the person binding picker"
        )
        expect("settings.personBindings.pickPerson.demo-person-robin", "Robin missing from picker").tap()
        expect("settings.personBindings.pickTarget.circle:demo-circle-family", "Family circle missing from target picker").tap()
        let saveButton: XCUIElement = scrollToElement(
            "settings.personBindings.editor.save",
            message: "Save binding button missing",
            listIdentifier: "settings.personBindings.editor"
        )
        saveButton.tap()

        _ = expect("settings.personBindings.row.demo-person-robin", "newly bound Robin row did not appear")
    }

    func testSettingsOwnerSharingSubpageListsSharedChaptersUnsharesAndStopsSharing() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "ownerSharing"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        let statusPill = expect("sharing.status-pill", "Joined status pill is missing")
        XCTAssertTrue(statusPill.label.contains("已加入"), "expected Joined pill in zh-Hans, got: \(statusPill.label)")

        let firstChapter = expect("sharing.chapter.journeyC", "first shared chapter row is missing")
        _ = expect("sharing.chapter.journeyB", "second shared chapter row is missing")
        _ = expect("sharing.chapter.journeyA", "third shared chapter row is missing")

        let unshareFirst = expect("sharing.chapter.unshare.journeyC", "unshare button missing on journeyC")
        unshareFirst.tap()

        let confirmUnshare = app.buttons["不再共享"].firstMatch
        XCTAssertTrue(confirmUnshare.waitForExistence(timeout: timeout), "unshare confirmation dialog did not appear")
        confirmUnshare.tap()

        XCTAssertTrue(firstChapter.waitForNonExistence(timeout: timeout), "journeyC remained listed after unsharing")
        XCTAssertTrue(expect("sharing.chapter.journeyB", "journeyB disappeared unexpectedly").exists)

        let stopButton = scrollToElement("sharing.stop", message: "Stop sharing button is missing", listIdentifier: "settings.sharing.page")
        stopButton.tap()

        let confirmStop = app.sheets.buttons["停止共享"].firstMatch.exists
            ? app.sheets.buttons["停止共享"].firstMatch
            : app.buttons.matching(NSPredicate(format: "label == '停止共享'")).allElementsBoundByIndex.last ?? app.buttons["停止共享"].firstMatch
        XCTAssertTrue(confirmStop.waitForExistence(timeout: timeout), "stop sharing confirmation button did not appear")
        confirmStop.tap()

        _ = expect("sharing.not-shared", "stopping sharing did not return to the not-shared state")
    }

    func testSettingsPartnerLeaveShowsUnsentCountAndBlocksOffline() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "partnerOfflineUnsent"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        let permissions = expect("sharing.partner-permissions", "partner permissions text is missing")
        XCTAssertTrue(
            permissions.label.contains("只有自己看得到的名字"),
            "partner permissions should mention private chapter name, got: \(permissions.label)"
        )
        _ = expect("sharing.received-chapter.journeyC", "received chapter row is missing")
        XCTAssertNil(find("sharing.stop", timeout: 0.5), "partner mode must never show owner Stop sharing action")
        XCTAssertNil(find("sharing.withdraw", timeout: 0.5), "partner mode must never show owner Withdraw invitation action")
        XCTAssertNil(find("sharing.chapter.unshare.journeyC", timeout: 0.5), "partner mode must never show per-chapter unshare button")

        let leaveButton = scrollToElement("sharing.leave", message: "Leave sharing button is missing", listIdentifier: "settings.sharing.page")
        leaveButton.tap()

        let dialogTitle = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '还有 3 条改动没发出去'")).firstMatch
        XCTAssertTrue(dialogTitle.waitForExistence(timeout: timeout), "unsent count title missing from leave dialog")
        let syncFirst = app.buttons["先同步再退出"].firstMatch
        let leaveAnyway = app.buttons["仍然退出（这 3 条不发了）"].firstMatch
        XCTAssertTrue(syncFirst.waitForExistence(timeout: timeout), "Sync first, then leave button missing")
        XCTAssertTrue(leaveAnyway.waitForExistence(timeout: timeout), "Leave anyway (3 unsent) button missing")

        syncFirst.tap()

        let problem = scrollToTopAndExpect("sharing.exit-problem", listIdentifier: "settings.sharing.page")
        XCTAssertTrue(problem.label.contains("要联网才能退出共享"), "expected offline leave refusal, got: \(problem.label)")
        XCTAssertTrue(expect("sharing.received-chapter.journeyC", "offline leave must keep local received chapters").exists)
    }

    func testSettingsInvitedStateShowsWaitingPillAndWithdrawAction() {
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsPhoneSharingDemo", "invitedWaiting",
            ] + TextSize.accessibility3.arguments
        )
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        let waitingPill = expect("sharing.status-pill", "Waiting pill is missing")
        XCTAssertTrue(waitingPill.label.contains("等待接受"), "expected Waiting pill in zh-Hans, got: \(waitingPill.label)")
        expectLargeText(waitingPill, tallerThan: 28)
        XCTAssertGreaterThan(waitingPill.frame.width, 20, "Waiting pill should not clip at AX text size")

        let withdrawButton = scrollToElement("sharing.withdraw", message: "Withdraw invitation button is missing", listIdentifier: "settings.sharing.page")
        XCTAssertGreaterThan(withdrawButton.frame.height, 24, "Withdraw button should remain full height at AX text size")
        withdrawButton.tap()

        let confirmWithdraw = app.sheets.buttons["撤回邀请"].firstMatch.exists
            ? app.sheets.buttons["撤回邀请"].firstMatch
            : app.buttons.matching(NSPredicate(format: "label == '撤回邀请'")).allElementsBoundByIndex.last ?? app.buttons["撤回邀请"].firstMatch
        XCTAssertTrue(confirmWithdraw.waitForExistence(timeout: timeout), "withdraw confirmation button did not appear")
        confirmWithdraw.tap()

        _ = expect("sharing.not-shared", "withdrawing invitation did not transition to not-shared state")
    }

    func testSettingsOwnerAndPartnerSharingLayoutAtAccessibilitySize() {
        // 08-07 ownerSharing at AX text size: status pill, sync row, per-chapter unshare, and Stop sharing stay unclipped.
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsPhoneSharingDemo", "ownerSharing",
            ] + TextSize.accessibility3.arguments
        )
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")
        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        let ownerPill = expect("sharing.status-pill", "Joined pill missing at AX text size")
        expectLargeText(ownerPill, tallerThan: 28)
        XCTAssertGreaterThan(ownerPill.frame.width, 20, "Joined pill should not clip at AX text size")
        _ = expect("sharing.sync", "sync row missing in ownerSharing at AX text size")
        let ownerUnshare = scrollToElement("sharing.chapter.unshare.journeyC", message: "per-chapter unshare button missing at AX text size", listIdentifier: "settings.sharing.page")
        XCTAssertGreaterThan(ownerUnshare.frame.height, 20, "per-chapter unshare button should stay full height at AX text size")
        let stopButton = scrollToElement("sharing.stop", message: "Stop sharing button missing at AX text size", listIdentifier: "settings.sharing.page")
        XCTAssertGreaterThan(stopButton.frame.height, 24, "Stop sharing button should stay full height at AX text size")

        // 08-08 partnerOfflineUnsent at AX text size: status pill, permissions copy, sync row, and Leave sharing stay unclipped.
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsPhoneSharingDemo", "partnerOfflineUnsent",
            ] + TextSize.accessibility3.arguments
        )
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")
        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        let partnerPill = expect("sharing.status-pill", "Partner Joined pill missing at AX text size")
        expectLargeText(partnerPill, tallerThan: 28)
        XCTAssertGreaterThan(partnerPill.frame.width, 20, "Partner Joined pill should not clip at AX text size")
        let permissions = expect("sharing.partner-permissions", "Partner permissions text missing at AX text size")
        XCTAssertGreaterThan(permissions.frame.height, 24, "Partner permissions text should not collapse at AX text size")
        _ = scrollToElement("sharing.sync", message: "sync row missing in partnerOfflineUnsent at AX text size", listIdentifier: "settings.sharing.page")
        let leaveButton = scrollToElement("sharing.leave", message: "Leave sharing button missing at AX text size", listIdentifier: "settings.sharing.page")
        XCTAssertGreaterThan(leaveButton.frame.height, 24, "Leave sharing button should stay full height at AX text size")
    }

    func testSettingsNotSharedSelectChaptersAndStartInvitation() {
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsPhoneSharingDemo", "notSharedOwnChapters",
            ] + TextSize.accessibility2.arguments
        )
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")

        let partnerEntry = expect("settings.partner", "the partner entry row is missing")
        XCTAssertTrue(partnerEntry.label.contains("和对方一起记录"), "not-shared settings row should invite starting sharing, got: \(partnerEntry.label)")
        partnerEntry.tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")
        expectLargeText(expect("sharing.not-shared", "not-shared intro text is missing"), tallerThan: 120)

        let inviteBefore = scrollToElement("sharing.invite", message: "Invite button is missing", listIdentifier: "settings.sharing.page")
        XCTAssertFalse(inviteBefore.isEnabled, "Invite button must be disabled before selecting any chapter")

        let rowC = scrollToTopAndExpect("sharing.not-shared.chapter.journeyC", listIdentifier: "settings.sharing.page")
        choose(rowC)
        let rowB = scrollToElement("sharing.not-shared.chapter.journeyB", message: "journeyB chapter row is missing", listIdentifier: "settings.sharing.page")
        choose(rowB)

        let inviteAfter = scrollToElement("sharing.invite", message: "Invite button missing after selecting chapters", listIdentifier: "settings.sharing.page")
        XCTAssertTrue(inviteAfter.isEnabled, "Invite button must enable after selecting 2 chapters")
        XCTAssertTrue(inviteAfter.label.contains("2"), "Invite button should reflect 2 chosen chapters, got: \(inviteAfter.label)")
        XCTAssertGreaterThan(inviteAfter.frame.height, 36, "Invite button should not clip at AX text size")
        inviteAfter.tap()

        // Nobody could open the link before the partner's account is named.
        _ = scrollToElement("sharing.partner-account.problem", message: "Inviting without an account must say what is missing", listIdentifier: "settings.sharing.page")
        XCTAssertNil(find("sharing.invite.hook", timeout: 0.5), "no invitation may be made without an account")
        let account = scrollToElement("sharing.partner-account", message: "the field for the partner's account is missing", listIdentifier: "settings.sharing.page")
        account.tap()
        account.typeText("partner@example.com\n")
        scrollToElement("sharing.invite", message: "Invite button missing after typing the account", listIdentifier: "settings.sharing.page").tap()

        let hook = expect("sharing.invite.hook", "UI-test share hook did not fire after tapping Invite")
        let hookValue = (hook.value as? String) ?? ""
        XCTAssertTrue(hookValue.hasPrefix("1:") && hookValue.contains("journeyB") && hookValue.contains("journeyC"), "unexpected share hook value: \(hookValue)")

        let waitingPill = scrollToTopAndExpect("sharing.status-pill", listIdentifier: "settings.sharing.page")
        XCTAssertTrue(waitingPill.label.contains("等待接受"), "starting invitation should transition into invited state, got: \(waitingPill.label)")
        _ = expect("sharing.resend", "Resend invitation button missing after starting invitation")
    }

    func testSettingsJoiningInvitationNeverOffersStartingAShare() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "notSharedJoining"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")
        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        scrollToTopAndExpect("sharing.not-shared.chapter.journeyC", listIdentifier: "settings.sharing.page").tap()
        let invite = scrollToElement("sharing.invite", message: "Invite button is missing", listIdentifier: "settings.sharing.page")
        XCTAssertFalse(invite.isEnabled, "while an invitation is being accepted, Invite must stay disabled even with a chapter chosen")
    }

    func testSettingsOwnerAddChaptersPickerSupportsSelectAllClearAndUnshareConfirm() {
        launch(
            language: "zh-Hans",
            more: [
                "-MomentsPhoneSharingDemo", "ownerPartialSharing",
            ] + TextSize.accessibility2.arguments
        )
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")
        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        expectLargeText(expect("sharing.status-pill", "Joined pill missing at AX text size"), tallerThan: 28)
        XCTAssertNil(find("sharing.chapter.journeyA", timeout: 0.5), "journeyA should start unshared in ownerPartialSharing")
        let addBtn = scrollToElement("sharing.chapters.add", message: "Add chapters button is missing", listIdentifier: "settings.sharing.page")
        XCTAssertGreaterThan(addBtn.frame.height, 16, "Add chapters button should remain readable at AX text size")
        addBtn.tap()

        let picker = expect("sharing.picker.sheet", "Chapter picker sheet did not open")
        let selectAll = expect("sharing.picker.selectAll", "Select All button is missing")
        selectAll.tap()
        let pickerRowA = scrollToElement("sharing.picker.row.journeyA", message: "journeyA missing from chapter picker", listIdentifier: "sharing.picker.sheet")
        XCTAssertEqual(pickerRowA.value as? String, "selected", "Select All should select journeyA")
        // Another device can have shared it a moment ago, so the row must not promise that only you see it.
        XCTAssertFalse(pickerRowA.label.contains("仅自己"), pickerRowA.label)
        expect("sharing.picker.done", "Done button missing in picker").tap()

        XCTAssertTrue(picker.waitForNonExistence(timeout: timeout), "adding chapters should save immediately without confirmation dialog")
        _ = scrollToElement("sharing.chapter.journeyA", message: "journeyA should appear in shared chapters after saving", listIdentifier: "settings.sharing.page")

        // Reopen picker, Clear all, then keep journeyB/journeyC and uncheck journeyA -> after Done the confirmation dialog must appear.
        let addAgain = scrollToTopAndExpect("sharing.chapters.add", listIdentifier: "settings.sharing.page")
        addAgain.tap()
        _ = expect("sharing.picker.sheet", "Chapter picker sheet did not reopen")
        expect("sharing.picker.clear", "Clear button is missing").tap()
        choose(expect("sharing.picker.row.journeyC", "journeyC missing from picker"))
        choose(scrollToElement("sharing.picker.row.journeyB", message: "journeyB missing from picker", listIdentifier: "sharing.picker.sheet"))
        expect("sharing.picker.done", "Done button missing in picker").tap()

        let confirmUnshare = app.buttons["不再共享"].firstMatch
        XCTAssertTrue(confirmUnshare.waitForExistence(timeout: timeout), "unchecking an already-shared chapter must require confirmation")
        confirmUnshare.tap()

        XCTAssertTrue(picker.waitForNonExistence(timeout: timeout), "picker did not dismiss after confirming unshare")
        XCTAssertNil(find("sharing.chapter.journeyA", timeout: 1.5), "journeyA should be removed after confirming unshare")
        _ = scrollToTopAndExpect("sharing.chapter.journeyC", listIdentifier: "settings.sharing.page")
    }

    func testInvitedStateResendInvitationReusesExistingShare() {
        launch(language: "zh-Hans", more: ["-MomentsPhoneSharingDemo", "invitedWaiting"])
        expect("settings.open", "the settings button is missing").tap()
        _ = expect("settings", "settings did not open")
        expect("settings.partner", "the partner entry row is missing").tap()
        _ = expect("settings.sharing.page", "Sharing management subpage did not push")

        _ = expect("sharing.chapter.journeyC", "journeyC should be listed in invitedWaiting")
        _ = expect("sharing.chapter.journeyB", "journeyB should be listed in invitedWaiting")

        let resendButton = expect("sharing.resend", "Send the invitation again button is missing")
        resendButton.tap()

        let hook = expect("sharing.invite.hook", "UI-test share hook did not fire on resend")
        let hookValue = (hook.value as? String) ?? ""
        XCTAssertTrue(hookValue.hasPrefix("1:") && hookValue.contains("journeyB") && hookValue.contains("journeyC"), "resend must hand the existing shared chapters to the share, got: \(hookValue)")

        let waitingPill = expect("sharing.status-pill", "Waiting pill disappeared after resend")
        XCTAssertTrue(waitingPill.label.contains("等待接受"), "expected Waiting pill after resend, got: \(waitingPill.label)")
        XCTAssertTrue(expect("sharing.chapter.journeyC", "journeyC disappeared after resend").exists)
        XCTAssertTrue(expect("sharing.chapter.journeyB", "journeyB disappeared after resend").exists)
    }

    /// Taps a chapter in a list of chapters to share once the list stands
    /// still, and checks that this chapter is the one now chosen.
    private func choose(_ row: XCUIElement) {
        waitUntilStill(row)
        XCTAssertEqual(row.value as? String, "unselected", "\(row.identifier) was chosen before the tap")
        row.tap()
        let chosen = expectation(for: NSPredicate(format: "value == %@", "selected"), evaluatedWith: row)
        XCTAssertEqual(XCTWaiter.wait(for: [chosen], timeout: timeout), .completed, "The tap did not choose \(row.identifier)")
    }

    /// Waits, up to 2 seconds, until a list that is still gliding has stopped.
    private func waitUntilStill(_ element: XCUIElement) {
        var last: CGRect = element.frame
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.2)
            let now: CGRect = element.frame
            if now == last { return }
            last = now
        }
    }

    /// XCTest calls a row hittable that lies half under the navigation bar,
    /// but on a real phone the bar takes the tap. A sheet's bar is the lowest
    /// one; the bar of the page behind the sheet does not count.
    private func isClearOfNavigationBar(_ element: XCUIElement) -> Bool {
        let bars: [CGRect] = app.navigationBars.allElementsBoundByIndex.map { (bar: XCUIElement) -> CGRect in bar.frame }
        let front: CGRect? = bars.max { (one: CGRect, other: CGRect) -> Bool in one.minY < other.minY }
        guard let front else { return true }
        return !front.intersects(element.frame)
    }

    /// Scrolls up until `identifier` can be tapped: in view, holding still and
    /// clear of the navigation bar.
    private func scrollToTopAndExpect(_ identifier: String, listIdentifier: String) -> XCUIElement {
        func ready(within wait: TimeInterval) -> XCUIElement? {
            guard let found = find(identifier, timeout: wait), found.isHittable else { return nil }
            waitUntilStill(found)
            return found.isHittable && isClearOfNavigationBar(found) ? found : nil
        }
        if let found = ready(within: 1.5) { return found }
        let list: XCUIElement = app.collectionViews[listIdentifier].firstMatch
        let target: XCUIElement = list.exists ? list : app
        for _ in 0..<4 {
            target.swipeDown()
            if let found = ready(within: 1.0) { return found }
        }
        let found: XCUIElement = expect(identifier, "expected \(identifier) near top of \(listIdentifier)")
        XCTAssertTrue(isClearOfNavigationBar(found), "\(identifier) is still under the navigation bar at \(found.frame)")
        return found
    }

    /// Native `List(.insetGrouped)` lazily materializes off-screen cells, so
    /// scroll the list down until `identifier` appears and is hittable.
    private func scrollToElement(
        _ identifier: String,
        message: String,
        maxSwipes: Int = 5,
        listIdentifier: String = "settings"
    ) -> XCUIElement {
        if let found = find(identifier, timeout: 1.5), found.isHittable {
            return found
        }
        let list: XCUIElement = app.collectionViews[listIdentifier].firstMatch
        let scrollTarget: XCUIElement = list.exists ? list : app
        for _ in 0..<maxSwipes {
            scrollTarget.swipeUp()
            if let found = find(identifier, timeout: 1.0), found.isHittable {
                return found
            }
        }
        return expect(identifier, message)
    }
}
