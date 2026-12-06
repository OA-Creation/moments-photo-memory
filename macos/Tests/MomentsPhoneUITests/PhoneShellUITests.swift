import XCTest

/// The app around the pages: the three tabs and the settings sheet, on the
/// synthetic three-chapter library.
final class PhoneShellUITests: PhoneUITestCase {
    func testTabsAndSettingsOpen() {
        launch()
        for tab in ["tab.recent", "tab.chapters", "tab.moments"] {
            XCTAssertTrue(openTab(tab), "the tab bar has no \(tab)")
        }
        XCTAssertTrue(openTab("tab.recent"))
        expect("settings.open", "the settings button is missing").tap()
        expect("settings", "settings did not open")
    }

    func testSignedOutOpensOnTheWelcomePage() {
        launch(scenario: "signedOut")
        expect("welcome.signIn", "a signed-out phone does not show the welcome page")
    }
}
