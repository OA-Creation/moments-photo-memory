import XCTest

/// Chapter films. The relay is the in-memory stand-in (`-MomentsUITestFilm`
/// starts this Mac already joined to it); nothing reaches a network,
/// the Keychain or Claude.
final class MomentsFilmUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 30

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// The owner's Settings: connected (no count shown), an invite
    /// for the partner's Mac, removing that Mac, and disconnecting.
    func testTheOwnerInvitesRemovesAndDisconnectsInSettings() {
        let app = launch(["-MomentsUITestFilm", "owner"])
        let page = openSettings(app)
        _ = element(app, "settings.film.relay", scrolling: page)
        XCTAssertTrue(exists(app, "settings.film.connected"), "Settings does not say the relay is connected")
        capture(app, named: "film-settings-owner-evidence")

        XCTAssertTrue(element(app, "settings.film.auto", scrolling: page).exists, "No auto-confirm switch for the partner's Mac")
        element(app, "settings.film.invite", scrolling: page).click()
        let make = app.descendants(matching: .any).matching(identifier: "settings.film.invite.make").firstMatch
        XCTAssertTrue(make.waitForExistence(timeout: launchTimeout), "Invite Partner asks about auto-confirm first")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.film.invite.auto").firstMatch.exists)
        make.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.film.send-invite").firstMatch.waitForExistence(timeout: launchTimeout),
                      "No invite to send after Invite Partner")
        XCTAssertTrue(exists(app, "settings.film.invite.valid"))

        element(app, "settings.film.remove", scrolling: page).click()
        let confirm = app.descendants(matching: .any).matching(identifier: "settings.film.remove.confirm").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: launchTimeout), "Removing the partner's Mac asks first")
        confirm.click()
        let removed = NSPredicate(format: "exists == false")
        expectation(for: removed, evaluatedWith: app.descendants(matching: .any).matching(identifier: "settings.film.remove").firstMatch)
        waitForExpectations(timeout: launchTimeout)

        element(app, "settings.film.disconnect", scrolling: page).click()
        let disconnect = app.descendants(matching: .any).matching(identifier: "settings.film.disconnect.confirm").firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: launchTimeout), "Disconnecting asks first")
        disconnect.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.film.import").firstMatch.waitForExistence(timeout: launchTimeout),
                      "After disconnecting, Settings offers to import an invite")
        app.terminate()
    }

    /// When the relay paused itself, only the owner's Settings says why,
    /// and Resume lets films start again.
    func testThePausedRelayIsResumedFromTheOwnersSettings() {
        let app = launch(["-MomentsUITestFilm", "owner", "-MomentsUITestFilmPaused"])
        let page = openSettings(app)
        _ = element(app, "settings.film.relay", scrolling: page)
        XCTAssertTrue(exists(app, "settings.film.paused"), "The owner isn't told why the relay paused")
        capture(app, named: "film-settings-paused-evidence")
        element(app, "settings.film.resume", scrolling: page).click()
        XCTAssertTrue(exists(app, "settings.film.connected"), "Resume didn't bring the relay back")
        app.terminate()
    }

    /// The partner's Mac cannot invite anyone; it only shows its link.
    func testThePartnersMacHasNoInvite() {
        let app = launch(["-MomentsUITestFilm", "partner"])
        let page = openSettings(app)
        _ = element(app, "settings.film.relay", scrolling: page)
        XCTAssertTrue(exists(app, "settings.film.invited"), "The partner's Mac doesn't say who invited it")
        XCTAssertTrue(exists(app, "settings.film.connected"))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "settings.film.invite").firstMatch.exists)
        capture(app, named: "film-settings-partner-evidence")
        app.terminate()
    }

    /// A whole film on the owner's Mac against the stand-in relay: the
    /// characters first, then a style, the script to read (a shot taken
    /// out), drawing, and the film's poster on the chapter page.
    func testTheOwnerMakesAChapterIntoAFilm() {
        let app = launch(["-MomentsUITestFilm", "owner"])
        openChapter(app)

        tap(app, "film.button")
        XCTAssertTrue(exists(app, "film.cast.start"), "The first film starts with the characters")
        capture(app, named: "film-01-cast-evidence")
        tap(app, "film.cast.start")

        tap(app, "film.banner.characters", timeout: 60)
        XCTAssertTrue(exists(app, "film.characters.card"), "The character card is not shown")
        capture(app, named: "film-02-characters-evidence")
        tap(app, "film.characters.approve")

        tap(app, "film.button")
        XCTAssertTrue(exists(app, "film.style.water"), "Making a film starts with the styles")
        tap(app, "film.style.water")
        capture(app, named: "film-03-start-evidence")
        tap(app, "film.start.go")

        tap(app, "film.banner.script", timeout: 60)
        let shots = app.descendants(matching: .any).matching(identifier: "film.script.shot")
        XCTAssertTrue(shots.firstMatch.waitForExistence(timeout: launchTimeout), "The script shows no shots")
        let before = shots.count
        capture(app, named: "film-04-script-evidence")
        app.descendants(matching: .any).matching(identifier: "film.script.delete").firstMatch.click()
        let fewer = NSPredicate { _, _ in shots.count == before - 1 }
        expectation(for: fewer, evaluatedWith: NSNull())
        waitForExpectations(timeout: launchTimeout)
        tap(app, "film.script.draw")

        XCTAssertTrue(exists(app, "film.poster", timeout: 90), "The film's poster did not appear on the chapter page")
        capture(app, named: "film-05-poster-evidence")
        tap(app, "film.poster")
        XCTAssertTrue(exists(app, "film.player"), "The poster does not open the film")
        XCTAssertTrue(exists(app, "film.player.save"), "The film has no Save as Video…")
        capture(app, named: "film-08-player-evidence")

        // "Change Style" offers the styles and goes back to the film.
        tap(app, "film.player.restyle")
        XCTAssertTrue(exists(app, "film.restyle.go"), "Change Style shows no styles")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "film.restyle.go").firstMatch.isEnabled,
                       "The style the film has now is not a change")
        capture(app, named: "film-09-restyle-evidence")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(exists(app, "film.player.revise"), "Cancel does not go back to the film")

        // "Change It": a sentence and one shot, then a second version comes in.
        tap(app, "film.player.revise")
        let wish = app.descendants(matching: .any).matching(identifier: "film.revise.wish").firstMatch
        XCTAssertTrue(wish.waitForExistence(timeout: launchTimeout), "Change It has nowhere to write")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "film.revise.go").firstMatch.isEnabled,
                       "Change It starts without a sentence")
        wish.click()
        wish.typeText("Make the cat a little rounder")
        tap(app, "film.revise.shot.s03")
        capture(app, named: "film-10-revise-evidence")
        tap(app, "film.revise.go")
        let steps = app.descendants(matching: .any).matching(identifier: "film.steps").firstMatch
        XCTAssertTrue(steps.waitForExistence(timeout: launchTimeout), "The change shows no progress")
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: steps)
        waitForExpectations(timeout: 90)

        // The earlier version can be played again.
        tap(app, "film.poster")
        tap(app, "film.player.versions")
        // The open menu's items belong to its button, newest first.
        let versions = app.descendants(matching: .any).matching(identifier: "film.player.versions").firstMatch
        var items = versions.descendants(matching: .menuItem)
        if !items.firstMatch.waitForExistence(timeout: 5) {
            // Where the menu hangs off the app instead: its items read "Version 2 · Watercolour".
            items = app.menuItems.matching(NSPredicate(format: "title CONTAINS %@ OR label CONTAINS %@", " · ", " · "))
        }
        XCTAssertTrue(items.firstMatch.waitForExistence(timeout: launchTimeout), "The versions menu doesn't open")
        XCTAssertEqual(items.count, 2, "Both versions are kept")
        capture(app, named: "film-11-versions-evidence")
        items.element(boundBy: 1).click()
        let first = NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", "1", "1")
        expectation(for: first, evaluatedWith: versions)
        waitForExpectations(timeout: launchTimeout)
        app.terminate()
    }

    /// "In your own words": a sample comes first; "That's it" keeps the
    /// style as a card and writes the script in it.
    func testAStyleInOwnWordsIsSampledFirstThenKeptAsACard() {
        let app = launch(["-MomentsUITestFilm", "owner", "-MomentsUITestFilmCharacters"])
        openChapter(app)
        tap(app, "film.button")
        tap(app, "film.style.custom")
        let go = app.descendants(matching: .any).matching(identifier: "film.start.go").firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: launchTimeout))
        XCTAssertFalse(go.isEnabled, "A sample starts without any words")
        let words = app.descendants(matching: .any).matching(identifier: "film.start.words").firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: launchTimeout), "In your own words has nowhere to write")
        words.click()
        words.typeText("Coloured pencils in a squared exercise book")
        capture(app, named: "film-12-own-words-evidence")
        tap(app, "film.start.go")

        tap(app, "film.banner.sample", timeout: 60)
        XCTAssertTrue(exists(app, "film.sample.understood"), "The sample doesn't say how Claude understood the words")
        capture(app, named: "film-13-sample-evidence")
        tap(app, "film.sample.words")
        XCTAssertTrue(exists(app, "film.start.words"), "Change the Words does not go back to the words")
        app.typeKey(.escape, modifierFlags: [])

        tap(app, "film.banner.sample")
        tap(app, "film.sample.take")
        tap(app, "film.banner.script", timeout: 60)
        XCTAssertTrue(exists(app, "film.script.draw"), "The script in the kept style didn't come")
        app.terminate()
    }

    /// A run that fails says so on the chapter page and offers to try again.
    func testAFailedRunOffersToTryAgain() {
        let app = launch(["-MomentsUITestFilm", "owner", "-MomentsUITestFilmCharacters", "-MomentsUITestFilmFail"])
        openChapter(app)
        tap(app, "film.button")
        tap(app, "film.start.go")
        XCTAssertTrue(exists(app, "film.banner.retry", timeout: 60), "A failed run offers no Try Again")
        capture(app, named: "film-06-failed-evidence")
        app.terminate()
    }

    /// The partner asked for this chapter's film: the owner's chapter says
    /// so with Cancel and Confirm, and Confirm sends it on its way.
    func testTheOwnerConfirmsThePartnersFilmOnItsChapter() {
        let app = launch(["-MomentsUITestFilm", "owner", "-MomentsUITestFilmCharacters", "-MomentsUITestFilmAsk", "journeyA"])
        openChapter(app)
        XCTAssertTrue(exists(app, "film.banner.confirm", timeout: 30), "The partner's request isn't on the chapter")
        XCTAssertTrue(exists(app, "film.banner.decline"), "No Cancel next to Confirm")
        capture(app, named: "film-07-partner-asks-evidence")
        tap(app, "film.banner.confirm")
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.descendants(matching: .any).matching(identifier: "film.banner.confirm").firstMatch)
        waitForExpectations(timeout: launchTimeout)
        app.terminate()
    }

    // MARK: Helpers

    private func openChapter(_ app: XCUIApplication) {
        tap(app, "sidebar.trips")
        tap(app, "trips.card.journeyA", timeout: 60)
        XCTAssertTrue(exists(app, "film.button"), "The chapter has no Film button")
    }

    private func exists(_ app: XCUIApplication, _ identifier: String, timeout: TimeInterval? = nil) -> Bool {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch.waitForExistence(timeout: timeout ?? launchTimeout)
    }

    private func tap(_ app: XCUIApplication, _ identifier: String, timeout: TimeInterval? = nil) {
        let element = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: timeout ?? launchTimeout), "\(identifier) never appeared")
        element.click()
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: launchTimeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: launchTimeout), "Moments opened no window")
        return app
    }

    /// Opens Settings on the AI & Films tab, where Chapter Films is, and
    /// unfolds its Advanced rows (the relay, the Macs on it, invite and
    /// disconnect), which start folded.
    private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let page = app.descendants(matching: .any).matching(identifier: "settings.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: launchTimeout), "Settings did not open")
        app.showSettingsTab(.aiFilms)
        let advanced = element(app, "settings.film.advanced-toggle", scrolling: page)
        let relay = app.descendants(matching: .any).matching(identifier: "settings.film.relay").firstMatch
        if !relay.exists {
            advanced.click()
        }
        XCTAssertTrue(relay.waitForExistence(timeout: launchTimeout), "Advanced did not unfold the relay rows")
        return page
    }

    /// An element of Settings, scrolled into view.
    private func element(_ app: XCUIApplication, _ identifier: String, scrolling page: XCUIElement) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        for _ in 0..<10 where !(element.exists && element.isHittable) {
            page.scroll(byDeltaX: 0, deltaY: -300)
        }
        XCTAssertTrue(element.waitForExistence(timeout: launchTimeout), "Settings has no \(identifier)")
        return element
    }

    private func capture(_ app: XCUIApplication, named name: String) {
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
