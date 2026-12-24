# iPhone · 在通知上直接回一句

maple 2026-12-22 22:57 看过样稿「一来一回」后说：「一来一回可以按照你的推荐做」（总协调转告）。
样稿和三语文字：`/mnt/project-files/design/reply-and-letters-2026-12-22/README.md`、`/mnt/project-files/design/reply-and-letters-2026-12-22/reply-and-letters.html`。
通知的外框、按钮位置和键盘由系统画，样稿只是示意；对照时看有没有、写的什么字。

<!-- approved: macos/Sources/MomentsPhone/App/PhoneNotifications.swift macos/Sources/MomentsPhone/Replies/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-notification-reply.locked | 锁屏 · 系统不显示预览（A1） | 只有「有新的内容」，没有名字、没有正文 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A1.png | — 通知由系统画，巡检截不到，看真机 | — 通知由系统画，发版前在真 iPhone 上看 |
| iphone-notification-reply.preview | 锁屏 · 认出本人后（A2） | 和原来的通知一样：谁写的，加开头 140 个字 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A2.png | — 通知由系统画，巡检截不到，看真机 | — 通知由系统画，发版前在真 iPhone 上看 |
| iphone-notification-reply.button | 长按通知（A3） | 下面多一个「回一句」，只有这一个按钮；轻点通知照旧打开那张照片 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A3.png | — 通知由系统画，巡检截不到，看真机 | `MomentsPhoneTests/PhoneNotificationReplyTests/testOnlyWhatCanBeAnsweredGetsTheButton` |
| iphone-notification-reply.typing | 打字（A4） | 系统的输入框和键盘，占位「写留言…」，按钮「发送」；锁着时先解锁才能发；发送后通知收起，什么都不弹 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A4.png | — 通知由系统画，巡检截不到，看真机 | — 键盘和解锁由系统管，发版前在真 iPhone 上试 |
| iphone-notification-reply.offline-saved | 没网时发送（A5） | 换成一条安静的「已经存好了」「联网后会自动发给对方。」，小群写群名；不响、不亮屏，不带写的字；发出去后自己收走 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A5.png | — 通知由系统画，巡检截不到，看真机 | `MomentsPhoneTests/PhoneSavedReplyTests/testWordsThatAreNotOutYetAreAnnounced` |
| iphone-notification-reply.offline-in-app | 没网时打开 App（A6） | 那句已经在回忆下面，带「还没同步」；同步后小标消失 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A6.png | 06-05 | `MomentsPhoneUITests/CommentsUITests/testACommentWrittenOfflineSaysItIsNotSynced` |
| iphone-notification-reply.sealed | 「写完一起拆」还封着（A7） | 没有「回一句」，也没有正文和字数；轻点打开那张照片 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A7.png | — 通知由系统画，巡检截不到，看真机 | `MomentsPhoneTests/PhoneNotificationReplyTests/testOnlyWhatCanBeAnsweredGetsTheButton` |
| iphone-notification-reply.not-sent | 原来那条已经不在了（A8） | 通知写「这句没发出去，字还在」，不说是谁删的；点开是「你写的这句还在」，有原句、「拷贝这句话」「不要了」；拷走或点「不要了」才清除，只关掉的话下次打开还在 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/A8.png | 06-03 | `MomentsPhoneUITests/CommentsUITests/testUnsentWordsAreShownWithTheReasonAndLetGo` |
