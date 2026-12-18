import XCTest

/// Release tour, iPhone exports (P-iOS-Export #23 PR A): postcard sheet from full-screen photo
/// and chapter story card sheet.
final class ExportTourUITests: PhoneTourCase {
    func test10ExportSheets() {
        begin("10", "明信片与回忆册", open: "photo/D0003")
        if let more = find("writing.more", timeout: 5) {
            more.tap()
            if let postcard = find("writing.more.postcard", timeout: 5) {
                postcard.tap()
                shot("01", "做成明信片", when: "phone.postcard.preview", else: "打开明信片弹窗后没有预览")
                find("phone.postcard.close", timeout: 3)?.tap()
            } else {
                missing("01", "做成明信片", "照片更多菜单里没有做成明信片")
            }
        } else {
            missing("01", "做成明信片", "照片全屏顶栏没有更多按钮")
        }

        relaunch(open: "chapter/journeyB")
        if let more = find("chapter.more", timeout: 5) {
            more.tap()
            if let story = find("chapter.more.storyCard", timeout: 5) {
                story.tap()
                shot("02", "做成故事卡", when: "phone.storyCard.preview", else: "打开故事卡弹窗后没有预览")
                find("phone.storyCard.close", timeout: 3)?.tap()
            } else {
                missing("02", "做成故事卡", "篇章更多菜单里没有做成故事卡")
            }
        } else {
            missing("02", "做成故事卡", "篇章顶栏没有更多按钮")
        }
        finish()
    }
}
