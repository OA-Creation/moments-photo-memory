# iPhone · 没网、同步中、要更新

maple 2026-12-03 23:14 认可手机样稿 v2，2026-12-04 00:24 全部定稿（含写完回忆那段的新版）。
样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「图库」「评论」「修改历史」「一起记录」已经改名）。

<!-- approved: macos/Sources/MomentsPhone/Status/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-status.offline | 阶段 1 · 没网 | 一条玻璃小条浮在内容上：「没有网络」+「N 条回忆先存在手机上，联网后自动同步。」；还没同步上去的那条回忆下面一个小云朵 +「还没同步」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C6-offline.png | 07-01 | `MomentsPhoneUITests/WelcomeStatusUITests/testOfflineShowsNoticeAndUnsentMemoryMark` |
| iphone-status.syncing | 阶段 1 · 同步中 | 只在第一次同步或一下来很多条时，篇章列表顶上一条「正在同步，还有 N 条」带进度线；平时同步好了什么都不显示 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C7-syncing.png | 07-02 | `MomentsPhoneUITests/WelcomeStatusUITests/testSyncingShowsProgressNotice` |
| iphone-status.update-needed | 阶段 1 · 需要更新 App | 篇章列表顶上一张卡：「要更新 Moments 才能继续同步」、一句说明（写的都还在手机上）、按钮「去 TestFlight 更新」；能看能写不受影响 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C11-update-needed.png | 07-03 | `MomentsPhoneUITests/WelcomeStatusUITests/testUpdateNeededShowsCardWithActionAndKeepsChaptersReadable` |
