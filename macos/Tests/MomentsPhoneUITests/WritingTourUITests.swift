import XCTest

/// Release tour, a photo and its memories, where one writes (package U3).
/// Covers B1/B2/E3/offline (05-01..05-04), B3 AI settled + "About this place"
/// (05-05), C10 "Earlier versions" sheet (05-06), and S5a quick-send sheets
/// behind DailyCirclesFlag (05-07..05-09).
final class WritingTourUITests: PhoneTourCase {
    func test05Writing() {
        begin("05", "写回忆", open: "memory/demo-memory-D0017-me")
        shot("01", "照片和两人的回忆", when: "writing.memory.opened", else: "从回忆链接打开后没找到那条回忆")

        relaunch(open: "photo/D0028")
        if let prompt = find("writing.prompt") {
            prompt.tap()
        }
        if let editor = find("writing.editor") {
            editor.tap()
            editor.typeText("Synthetic draft note.")
            _ = find("writing.draftSaved", timeout: 5)
            shot("02", "点照片直接打字")

            let blankArea = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
            blankArea.tap()
            shot("03", "离开输入框后落底", when: "writing.panel.reading", else: "点空白处离开后没切回阅读面板")
        } else {
            missing("02", "点照片直接打字", "打开未写回忆的照片后没进入打字状态")
            missing("03", "离开输入框后落底", "因为没进入打字状态，无法离开输入框")
        }

        relaunch(scenario: "offline", open: "memory/demo-memory-D0029-me")
        shot("04", "没同步的回忆小云朵", when: "writing.unsent", else: "离线模式下没看到未同步小云朵")

        relaunch(open: "photo/D0024")
        if let toggle = find("writing.place.aboutToggle") {
            toggle.tap()
            shot("05", "AI 整理好和关于这个地方", when: "writing.place.aboutCard", else: "点开引号后没看到关于这个地方")
        } else {
            missing("05", "AI 整理好和关于这个地方", "没找到地点介绍的引号按钮")
        }

        relaunch(open: "photo/D0003")
        if let earlier = find("writing.earlierVersions.own") {
            earlier.tap()
            shot("06", "以前的版本", when: "writing.earlierVersions.sheet", else: "点开以前的版本后没弹出面板")
        } else {
            missing("06", "以前的版本", "没找到以前的版本入口按钮")
        }

        // Reuse one -MomentsDailyCircles YES launch for the three S5a quick-send sheets.
        relaunch(open: "photo/D0028", more: ["-MomentsDailyCircles", "YES"])
        if let prompt = find("writing.prompt") {
            prompt.tap()
        }
        if let pill = find("writing.recipient.pill") {
            pill.tap()
            shot("07", "收件人多选面板", when: "recipient.picker.sheet", else: "点收件人胶囊后没弹出收件人面板")

            if let newCircle = find("recipient.picker.newCircle") {
                newCircle.tap()
                shot("08", "新建日常小群面板", when: "circle.manage.sheet", else: "点新建小群后没弹出建群面板")
                find("circle.manage.close")?.tap()
            } else {
                missing("08", "新建日常小群面板", "没找到新建小群入口")
            }

            if let pillAgain = find("writing.recipient.pill") {
                pillAgain.tap()
                if let systemShare = find("recipient.picker.action.systemShare") {
                    systemShare.tap()
                    let shareSheet = app.otherElements["ActivityListView"]
                    if shareSheet.waitForExistence(timeout: 8) || app.buttons["Close"].waitForExistence(timeout: 4) {
                        shot("09", "系统分享卡片面板")
                    } else {
                        missing("09", "系统分享卡片面板", "点分享给其他朋友后没弹出系统分享面板")
                    }
                } else {
                    missing("09", "系统分享卡片面板", "没找到分享给其他朋友入口")
                }
            } else {
                missing("09", "系统分享卡片面板", "关闭建群面板后没找到收件人胶囊")
            }
        } else {
            missing("07", "收件人多选面板", "没找到右上角收件人胶囊")
            missing("08", "新建日常小群面板", "因为没打开收件人面板，无法进入新建小群")
            missing("09", "系统分享卡片面板", "因为没打开收件人面板，无法拉起系统分享")
        }

        // Batch 5 SC2: full-screen bottom filmstrip in reading mode and clean unwritten browse mode.
        relaunch(open: "photo/D0029")
        shot("10", "底部缩略图条 · 阅读态常显", when: "writing.filmstrip", else: "多张照片阅读态没显示底部缩略图条")

        relaunch(open: "photo/D0028")
        shot("11", "底部缩略图条 · 未写干净浏览", when: "writing.filmstrip", else: "未写回忆干净浏览态没显示底部缩略图条")
        // Batch 5 CA3: five memory stamps, frosted blind-box veil, and opt-in Reveal together toggle.
        relaunch(open: "photo/D0017", more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"])
        if let trigger = find("memory.stamps.trigger.demo-memory-D0017-partner") {
            trigger.tap()
            shot("12", "心意小印托盘与对方暖梅小印", when: "memory.stamps.tray.demo-memory-D0017-partner", else: "点开小印入口后没看到 5 枚心意小印托盘")
        } else {
            missing("12", "心意小印托盘与对方暖梅小印", "对方回忆下方没看到心意小印入口")
        }

        relaunch(open: "photo/D0032", more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"])
        shot("13", "写完一起拆磨砂轻遮罩", when: "writing.memory.masked", else: "对方封存回忆上没看到暖纸磨砂轻遮罩")

        relaunch(open: "photo/D0028", more: ["-MomentsCoupleRituals", "YES"])
        if let prompt = find("writing.prompt") {
            prompt.tap()
        }
        if let toggle = find("memory.blindbox.toggle.D0028") {
            toggle.tap()
            shot("14", "新回忆写完一起拆开关", when: "memory.blindbox.hint.D0028", else: "开启写完一起拆后没看到温和提示文案")
        } else {
            missing("14", "新回忆写完一起拆开关", "写新回忆时没看到写完一起拆开关胶囊")
        }

        // V14-7: iPhone voice memories playback (partner plum + own terracotta) and hands-free recording bar.
        relaunch(open: "photo/D0029", more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"])
        shot("15", "语音回忆回放（对方梅子紫与我赤陶）", when: "voice.strip.demo-voice-D0029-me.play", else: "开启语音回忆开关后没看到语音波形条")

        relaunch(open: "photo/D0028", more: ["-MomentsVoiceMemories", "YES"])
        if let mic = find("writing.voice.mic") {
            mic.tap()
            shot("16", "语音回忆免按录音条", when: "writing.voice.handsFree", else: "轻点麦克风后没进入免按录音条")
        } else {
            missing("16", "语音回忆免按录音条", "未写回忆浏览态没看到麦克风入口")
        }

        relaunch(open: "photo/D0029")
        if let audience = find("writing.audience") {
            audience.tap()
            shot("17", "谁看得到这张照片", when: "writing.audience.why", else: "点小字后没弹出说明")
        } else {
            missing("17", "谁看得到这张照片", "地点下面没看到谁看得到的小字")
        }
        finish()
    }
}
