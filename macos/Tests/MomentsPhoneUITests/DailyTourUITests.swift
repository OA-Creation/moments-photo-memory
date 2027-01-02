import XCTest

/// Release tour, iPhone quick-send, recipient picker, circle creation, and 5-second
/// undo banner (group 11, behind `-MomentsDailyCircles YES`).
final class DailyTourUITests: PhoneTourCase {
    func test11DailyQuickSend() {
        begin("11", "日常快发", open: "photo/D0028", more: ["-MomentsDailyCircles", "YES", "-MomentsDailyFirstSendFails"])

        if let prompt = find("writing.prompt") {
            prompt.tap()
        }
        if let editor = find("writing.editor") {
            editor.tap()
            editor.typeText("Synthetic daily memory.")
            shot("01", "快发写作态与组合发送键", when: "writing.recipient.pill", else: "没看到右上角收件人组合发送键")
        } else {
            missing("01", "快发写作态与组合发送键", "没进入打字写作态")
        }

        if let pill = find("writing.recipient.pill") {
            pill.tap()
            shot("02", "收件人多选面板", when: "recipient.picker.sheet", else: "点收件人胶囊后没弹出收件人面板")
        } else {
            missing("02", "收件人多选面板", "没找到收件人胶囊")
        }

        find("recipient.picker.close")?.tap()

        if let sendButton = find("writing.recipient.send") {
            sendButton.tap()
            shot("04", "发出后 5 秒真撤回条", when: "daily.undo.banner", else: "点发送后没出现 5 秒撤回条")
        } else {
            missing("04", "发出后 5 秒真撤回条", "没找到发送圆钮")
        }
        shot("05", "日常没发出去的提示", when: "daily.failed.notice", else: "没发出去时没有提示")
        // Making a circle is not offered for now, so this stop asks for it (`NewCircleFlag`).
        relaunch(open: "photo/D0028", more: ["-MomentsDailyCircles", "YES", "-MomentsNewCircle", "YES"])
        find("writing.prompt")?.tap()
        find("writing.recipient.pill")?.tap()
        if let newCircle = find("recipient.picker.newCircle") {
            newCircle.tap()
            shot("03", "新建日常小群面板", when: "circle.manage.sheet", else: "点新建小群后没弹出建群面板")
            find("circle.manage.close")?.tap()
        } else {
            missing("03", "新建日常小群面板", "没找到新建小群入口")
        }
        finish()
    }
}
