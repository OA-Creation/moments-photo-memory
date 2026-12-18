# iPhone · 第一次打开

maple 2026-12-03 23:14 认可手机样稿 v2，2026-12-04 00:24 全部定稿（含写完回忆那段的新版）。
样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「图库」「评论」「修改历史」「一起记录」已经改名）。

<!-- approved: macos/Sources/MomentsPhone/Welcome/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-welcome.no-icloud | 阶段 1 · 没登录 iCloud | 先放纸飞机一秒动画（和 Mac 欢迎页同一段），背景是从图标取的暖色柔光；「Moments」和一句「和对方一起，记下照片背后的故事」；底部一块玻璃卡：「先登录 iCloud」与一步登录指引（打开系统「设置」，轻点最上方登录 Apple 账号，再回到 Moments；无会跳错页的「打开设置」按钮） | 2026-12-15 | /mnt/project-files/design/approved-mockups/iphone/screens/31-icloud-welcome.png | 01-01 | `MomentsPhoneUITests/WelcomeStatusUITests/testSignedOutShowsWelcomeCardWithOneStepGuide` |
| iphone-welcome.no-shared | 阶段 1 · 登录了还没有共享 | 篇章页中间：小纸飞机、「还没有结伴的篇章」、说明在 Mac 或这台 iPhone 上都可选篇章邀请对方，并附「前往共享设置」按钮直达共享设置子页；分隔线下「是对方邀请你？在手机上点开对方发来的链接就能加入。」；右上只有头像 | 2026-12-18 | /mnt/project-files/design/1.1.0/P-PhoneShare/index.html | 01-02 | `MomentsPhoneUITests/WelcomeStatusUITests/testNotSharedAndEmptyChaptersStates`, `MomentsPhoneUITests/WelcomeStatusUITests/testNoSharedEmptyStateOffersGoToSharingSettings` |
| iphone-welcome.joining | 阶段 1 · 已经有共享，直接进 | 不用再点邀请，直接进篇章；顶上一条提示「正在加入结伴的篇章，照片马上会出现在这里。」，篇章卡一张张加载出来（还没来的是灰色占位） | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C3-joining.png | 01-03 | `MomentsPhoneUITests/WelcomeStatusUITests/testJoiningShowsBannerAndSyncNoticeTogether` |
