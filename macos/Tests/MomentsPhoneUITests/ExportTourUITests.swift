import XCTest

/// Release tour, iPhone exports (P-iOS-Export #23): postcard sheet from full-screen photo,
/// chapter story card sheet, chapter memory book PDF sheet, and year recap PDF sheet.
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

            more.tap()
            if let book = find("chapter.more.memoryBook", timeout: 5) {
                book.tap()
                shot("03", "做成回忆册 PDF", when: "phone.chapterBook.preview", else: "打开篇章回忆册弹窗后没有预览")
                find("phone.chapterBook.close", timeout: 3)?.tap()
            } else {
                missing("03", "做成回忆册 PDF", "篇章更多菜单里没有做成回忆册 PDF")
            }
        } else {
            missing("02", "做成故事卡", "篇章顶栏没有更多按钮")
            missing("03", "做成回忆册 PDF", "篇章顶栏没有更多按钮")
        }

        shotAlbumPage()

        if app.state != .notRunning { app.terminate() }
        launch(language: language, more: ["-MomentsPhoneYearRecapPDF"])
        shot("04", "存成年度回忆册 PDF", when: "phone.yearPDF.preview", else: "打开年度回忆册弹窗后没有预览")
        finish()
    }

    /// One page of the book being changed, and the photos it can be given.
    /// The third spread of this chapter is 3 January: `D0003` with words from
    /// both people, and a second photo of that day that is not in the book.
    private func shotAlbumPage() {
        relaunch(open: "chapter/journeyA")
        find("chapter.more", timeout: 5)?.tap()
        find("chapter.more.memoryBook", timeout: 5)?.tap()
        find("phone.album.spread.2")?.tap()
        guard let page = pageInView() else {
            missing("05", "回忆册改一页", "翻到第 3 个跨页，没有能点的页")
            missing("06", "回忆册换照片", "没有打开能改的页")
            return
        }
        page.tap()
        shot("05", "回忆册改一页", when: "phone.album.editedPage", else: "点一页后没有打开这一页")
        // The photos can be below the edge of the sheet.
        let photo = app.buttons.matching(identifier: "phone.album.swap").firstMatch
        for _ in 0..<3 where !(photo.exists && photo.isHittable) {
            app.swipeUp()
            settle(0.6)
        }
        if photo.exists {
            photo.tap()
            shot("06", "回忆册换照片", when: "phone.album.candidate", else: "点照片后没有可换的照片")
        } else {
            missing("06", "回忆册换照片", "这一页没有可换的照片")
        }
    }

    /// The right page of the spread in view, once the book has turned to it.
    /// The cover and the map are no buttons.
    private func pageInView() -> XCUIElement? {
        let pages = app.buttons.matching(identifier: "phone.album.page")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let page = pages.allElementsBoundByIndex.last(where: { $0.isHittable }) { return page }
            settle(0.3)
        } while Date() < deadline
        return nil
    }
}
