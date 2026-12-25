# Mac · 共享时选人

maple 2026-12-25 看过样稿，点了「可以，开始做」，又写「好，那就没问题了，可以开始做了」。
样稿和三语文字：`/mnt/project-files/design/share-per-person-2026-12-25/index.html`；iPhone 的同一套在 `iphone-share-people.md`。
Mac 只画了 `pick` 一张；其余各行的内容照 iPhone 那张图，用设置 › 共享现有的行、弹窗和提问来放。

还没做、以后的 PR 补行：自己和对方选的头像、名字（样稿 04 的那一半和 15），加入后对上人物（05、06，和 08 里「对应的人物」），两个被共享的人互相看字（13、14）。
没有新的人、也还不能邀请时，App 里和以前一模一样，`leave-share.md`、`sync-trouble.md`、`account-check.md` 照常有效。

<!-- approved: macos/Sources/Moments/Sharing/SharePeople*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-share-people.pick | 共享给谁 · 已有人加入 | 从篇章右上角「共享」弹出。「已经结伴的人」每人一行：小脸、名字、结伴的篇章几个，每次打开都没有勾，点了才勾上；「照片里还有」列出还没加入的人，右边「发链接…」；左下「发链接给别人…」，右下按钮写「共享给」加名字 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/16-mac-pick.png | 20-01 | `MomentsUITests/MomentsSharePeopleUITests/testPickingAPersonSharesTheChapterWithThem` |
| mac-share-people.pick-empty | 共享给谁 · 还没有人加入 | 「照片里有」的人，每人右边「发链接…」；「发链接给别人…」；小字写一个链接只有一个人能用；没有共享按钮 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/02-pick-empty.png | 20-02 | `MomentsUITests/MomentsSharePeopleUITests/testNobodyJoinedYetAndNoConnection` |
| mac-share-people.offline | 发链接 · 没联网 | 写「没联网，链接还没做好。联网后再试一次。」；按钮「再试一次」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/11-offline.png | 20-03 | `MomentsUITests/MomentsSharePeopleUITests/testNobodyJoinedYetAndNoConnection` |
| mac-share-people.unshare | 对一个人取消一个篇章 | 先问一次：写明是谁、哪个篇章、会从对方的设备上消失、对方写过的字留在这里、还有谁照常看得到 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/09-unshare.png | 20-04 | `MomentsUITests/MomentsSharePeopleUITests/testTakingAChapterBackAsksAndNamesWhoKeepsIt` |
| mac-share-people.settings | 设置 › 共享 | 「结伴的人」一人一行，写结伴的篇章几个和同步状态；没用过的链接也占一行，右边「撤回」；还有「发链接给别人…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/07-settings.png | 20-05 | `MomentsUITests/MomentsSharePeopleUITests/testSettingsListsEverybodyAndStopsWithOne` |
| mac-share-people.left | 对方自己退出了 | 不弹窗；设置 › 共享里那个人的一行写「已退出共享」，右边「重新发链接…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/12-left.png | 20-05 | `MomentsUITests/MomentsSharePeopleUITests/testSettingsListsEverybodyAndStopsWithOne` |
| mac-share-people.person | 一个人的一页 | 哪年哪月加入；结伴的篇章逐个列出，每个右边「不再共享…」；「添加篇章…」；最下面「停止和某某共享…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/08-person.png | 20-06 | `MomentsUITests/MomentsSharePeopleUITests/testSettingsListsEverybodyAndStopsWithOne` |
| mac-share-people.stop | 停止和一个人共享 | 先问一次：写明几个篇章会从对方的设备上消失、对方写过的字留下、自己的照片和回忆不会删、想再共享要重新发链接 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/10-stop.png | 20-07 | `MomentsUITests/MomentsSharePeopleUITests/testSettingsListsEverybodyAndStopsWithOne` |
| mac-share-people.join | 对方第一次打开链接 | 「加入某某的共享」；按钮「加入」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/04-join.png | 20-08 | `MomentsUITests/MomentsSharePeopleUITests/testAnOpenedLinkAsksBeforeJoining` |
