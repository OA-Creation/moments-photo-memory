import XCTest

/// Release tour, Settings (package U7): the sheet from the toolbar and its
/// Send Diagnostics preview sheet.
final class SettingsTourUITests: PhoneTourCase {
    func test08Settings() {
        begin("08", "设置")
        if let button = find("settings.open") {
            button.tap()
            shot("01", "设置", when: "settings", else: "点设置按钮没打开设置")
            if let diagnostics = find("settings.sendDiagnostics") {
                if !diagnostics.isHittable { app.swipeUp() }
                diagnostics.tap()
                shot("02", "发送诊断", when: "diagnostics.send-sheet", else: "点发送诊断没打开预览弹窗")
                find("diagnostics.close", timeout: 5)?.tap()
            } else {
                missing("02", "发送诊断", "设置里没有发送诊断按钮")
            }
            find("settings.close", timeout: 5)?.tap()
        } else {
            missing("01", "设置", "工具栏没有设置按钮")
            missing("02", "发送诊断", "工具栏没有设置按钮")
        }
        finish()
    }
}
