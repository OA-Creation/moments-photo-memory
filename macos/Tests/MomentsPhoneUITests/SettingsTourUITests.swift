import XCTest

/// Release tour, Settings (package U7): the sheet from the toolbar.
final class SettingsTourUITests: PhoneTourCase {
    func test08Settings() {
        begin("08", "设置")
        if let button = find("settings.open") {
            button.tap()
            shot("01", "设置", when: "settings", else: "点设置按钮没打开设置")
        } else {
            missing("01", "设置", "工具栏没有设置按钮")
        }
        finish()
    }
}
