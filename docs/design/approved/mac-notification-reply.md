# Mac · 在通知上直接回一句

maple 2026-12-22 22:57 看过样稿「一来一回」后说：「一来一回可以按照你的推荐做」（总协调转告）。
样稿和三语文字：`/mnt/project-files/design/reply-and-letters-2026-12-22/README.md`、`/mnt/project-files/design/reply-and-letters-2026-12-22/reply-and-letters.html`。
通知的外框、按钮位置和键盘由系统画，样稿只是示意；对照时看有没有、写的什么字。

<!-- approved: macos/Sources/Moments/Sharing/PartnerNotifier.swift macos/Sources/Moments/Sharing/NotificationCategories.swift macos/Sources/Moments/Sharing/MacNotificationReplies.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-notification-reply.button | 指针移到通知上，直接打字（M1） | 指针移上去才出现「回一句」，点了直接打字，按钮「发送」；还封着的没有按钮，也没有正文 | 2026-12-22 | /mnt/project-files/design/reply-and-letters-2026-12-22/screens/M1.png | — 通知由系统画，巡检截不到，看真机 | `MomentsTests/MacNotificationReplyTests/testTheMacKnowsTheReplyButtonBesideTheFilmButtons` |
