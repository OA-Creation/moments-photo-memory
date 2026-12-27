import XCTest

/// Release tour, sharing a chapter with friends: what to share, who is in
/// it, adding and taking out photos, and no connection.
final class ChapterFriendsTourUITests: PhoneTourCase {
    private static let samples = "-MomentsUITestChapterFriends"

    func test16ChapterFriendsOwner() {
        begin("16", "把篇章共享给朋友", open: "chapter/journeyA", more: [Self.samples])
        openSheet()
        shot("01", "选要共享的照片", when: "owner-chapter.share", else: "更多菜单没有打开共享给朋友的页面")

        relaunch(open: "chapter/journeyB", more: [Self.samples])
        openSheet()
        shot("02", "谁在这个篇章里", when: "owner-chapter.invite", else: "已共享的篇章没有显示里面的人")
        find("owner-chapter.invite", timeout: 5)?.tap()
        shot("03", "邀请前确认", when: "owner-chapter.invite", else: "点邀请没有出确认")

        relaunch(open: "chapter/journeyB", more: [Self.samples])
        openSheet()
        app.swipeUp()
        find("owner-chapter.add", timeout: 5)?.tap()
        shot("04", "加照片", when: "owner-chapter.add.confirm", else: "点加照片没有打开选照片页")

        relaunch(open: "chapter/journeyB", more: [Self.samples, "-MomentsUITestChapterFriendsOffline"])
        openSheet()
        app.swipeUp()
        find("owner-chapter.take-out", timeout: 5)?.tap()
        shot("05", "拿掉照片", when: "owner-chapter.take-out.confirm", else: "点拿掉照片没有打开选照片页")
        find("owner-chapter.photo.D0015", timeout: 5)?.tap()
        find("owner-chapter.take-out.confirm", timeout: 5)?.tap()
        app.swipeDown()
        shot("06", "没联网：还没拿掉", when: "owner-chapter.waiting", else: "没联网时没有说朋友还看得到")

        relaunch(more: [Self.samples, "-MomentsUITestChapterFriendsMissing"])
        if openTab("tab.chapters"), app.alerts.firstMatch.waitForExistence(timeout: 5) {
            shot("07", "一个篇章不见了")
        } else {
            missing("07", "一个篇章不见了", "没有问要不要停止共享")
        }
        finish()
    }

    private func openSheet() {
        find("chapter.more")?.tap()
        find("chapter.more.friends", timeout: 5)?.tap()
        _ = find("owner-chapter.close", timeout: 5)
    }
}
