# 加入共享时说清在做什么；原图不见了说清

maple 2026-12-01 01:14「未提到的都按推荐」，11:50 看过说「可以」，做进 #237。12-05 改名（#329）以后「共享的旅行」叫「结伴的篇章」。样稿：/mnt/project-files/archive/handoff/joining-and-missing-original-mock-2026-12-01.html。

<!-- approved: macos/Sources/Moments/Library/LibraryView.swift macos/Sources/Moments/Library/PhotoViewer.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| joining-and-original.joining | 她点了邀请链接 · 正在加入 | 时刻页上方一行「正在加入…，照片马上会出现在这里。」，下面照常是导入按钮 | 2026-12-01 | /mnt/project-files/design/approved-mockups/joining-and-original/01-joining.png | — 要真的邀请链接，巡检拍不到 | — 界面测试造不出邀请链接；真机实测看 |
| joining-and-original.join-failed | 她点了邀请链接 · 加入失败 | 「⚠ 没能加入…」、系统给的原因和「再试一次」 | 2026-12-01 | /mnt/project-files/design/approved-mockups/joining-and-original/02-join-failed.png | — 要真的邀请链接 | — 同上 |
| joining-and-original.original-missing | 大图 · 原图被删或挪走 | 大图上「⚠ 找不到原图」，和「磁盘未连接」同一个样式、同一个位置；磁盘没连、原图还在 iCloud、没给「照片」权限时不显示这句 | 2026-12-01 | /mnt/project-files/design/approved-mockups/joining-and-original/03-original-missing.png | — 巡检的演示照片既不在文件夹里也不在「照片」App 里，出不了这一行；界面测试用测试开关造出来并截图 | `MomentsUITests/MomentsUITests/testViewerSaysWhyTheOriginalDidNotComeAndTriesAgain` |
