# 退出共享

maple 2026-12-05 在整体审查第 9 条上回「按推荐」：她点「退出」时还有没发出去的改动，先说还有几条，给「先同步再退出」；没联网时直接说「要联网才能退出共享」，服务器那边成功了才拆本机同步。
样稿是审查报告第 9–12 条改后图第 9 行的右边一格；没联网时的那句写在报告第 9 条的做法里。

<!-- approved: macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| leave-share.unsent | 设置 · 共享 · 她点「退出」时还有没发出去的改动 | 标题「还有 3 条改动没发出去」；一句「先同步再退出，对方才收得到你最后写的这些。没联网时要先联网才能退出。」；三个按钮「先同步再退出」（强调色）、「仍然退出（这 3 条不发了）」（红字）、「取消」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png | 11-03 | `MomentsUITests/MomentsSharingUITests/testLeavingWithChangesNotSentAsksFirstAndStaysOffline` |
| leave-share.offline | 设置 · 共享 · 没联网时退出 | 不退出，直接说「要联网才能退出共享」；没发出去的改动还在 | 2026-12-05 | https://claude.ai/artifact/HYPvwQAnGHQL2f4So4cbo9 | 11-04 | `MomentsUITests/MomentsSharingUITests/testLeavingWithChangesNotSentAsksFirstAndStaysOffline` |
