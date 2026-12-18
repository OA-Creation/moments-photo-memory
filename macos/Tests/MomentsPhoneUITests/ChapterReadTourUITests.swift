import XCTest

/// Release tour, reading a chapter (package U2): cover header, scrolled
/// reading state with collapsed title and replies, the in-chapter filter
/// sheet, and the long-press menu on a photo.
final class ChapterReadTourUITests: PhoneTourCase {
    func test04ChapterRead() {
        begin("04", "读篇章", open: "chapter/journeyB")
        shot("01", "打开一个篇章", when: "chapter.cover", else: "打开篇章后没有封面")

        if let expandRoute = find("chapter.route.expand", timeout: 5) {
            expandRoute.tap()
            shot("05", "篇章小路线大图", when: "chapter.route.map", else: "点展开地图后没有打开篇章路线大图")
            if let closeMap = find("chapter.route.map.close", timeout: 5) {
                closeMap.tap()
                settle(0.4)
            }
        } else {
            missing("05", "篇章小路线大图", "篇章页封面下没有小路线卡展开按钮")
        }

        let scrollView: XCUIElement = app.scrollViews.firstMatch
        if scrollView.waitForExistence(timeout: 5) {
            for _ in 0..<4 {
                scrollView.swipeUp()
                settle(0.3)
                if find("chapter.comment", timeout: 1) != nil && find("chapter.bar.title", timeout: 1) != nil {
                    break
                }
            }
        }
        shot("02", "往下读篇章", when: "chapter.bar.title", else: "往下滑后顶栏没有收起篇章标题")

        if let filterButton = find("chapter.filter", timeout: 5) {
            filterButton.tap()
            shot("03", "篇章筛选", when: "chapter.filterSheet", else: "点筛选后没有弹出筛选面板")
            if let closeButton = find("chapter.filter.close", timeout: 5) {
                closeButton.tap()
            }
        } else {
            missing("03", "篇章筛选", "篇章页顶栏没有筛选按钮")
        }

        if let photo = find("chapter.photo", timeout: 5) {
            photo.press(forDuration: 1.2)
            shot("04", "长按照片", when: "chapter.photo.favorite", else: "长按照片后没有浮起预览和菜单")
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        } else {
            missing("04", "长按照片", "篇章里没有照片")
        }

        if let slideshowButton = find("chapter.slideshow", timeout: 5) {
            slideshowButton.tap()
            shot("06", "篇章回忆放映", when: "slideshow.root", else: "点放映后没有打开篇章放映")
            if let closeButton = find("slideshow.close", timeout: 5) {
                closeButton.tap()
            }
        } else {
            missing("06", "篇章回忆放映", "篇章封面右上没有放映按钮")
        }

        // Batch 5 CA3: five memory stamps, partner stamp badge, and blind-box veil in Chapter Read.
        relaunch(open: "chapter/journeyC", more: ["-MomentsCoupleRituals", "YES", "-MomentsUITestBlindBoxSeed", "-MomentsUITestCoupleStamps"])
        let chapterScroll: XCUIElement = app.scrollViews.firstMatch
        if chapterScroll.waitForExistence(timeout: 5) {
            for _ in 0..<6 {
                if let opened = find("memory.blindbox.opened.D0029", timeout: 0.8), opened.isHittable { break }
                chapterScroll.swipeUp()
                settle(0.3)
            }
        }
        shot("07", "篇章阅读心意小印与已一起拆开", when: "memory.blindbox.opened.D0029", else: "篇章阅读页没看到已一起拆开与心意小印")

        // V14-7b: compact voice memory playback strips inside Chapter Read.
        relaunch(open: "chapter/journeyC", more: ["-MomentsVoiceMemories", "YES", "-MomentsUITestVoiceSeed"])
        let voiceScroll: XCUIElement = app.scrollViews.firstMatch
        if voiceScroll.waitForExistence(timeout: 5) {
            for _ in 0..<6 {
                if let strip = find("voice.strip.demo-voice-D0029-me.play", timeout: 0.8), strip.isHittable { break }
                voiceScroll.swipeUp()
                settle(0.3)
            }
        }
        shot("08", "篇章阅读紧凑语音波形条", when: "voice.strip.demo-voice-D0029-me.play", else: "篇章阅读页没看到紧凑语音波形条")

        finish()
    }
}
