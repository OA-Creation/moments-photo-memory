# 换账号或退出 iCloud 后，共享自己接上

<!-- approved: macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

maple 2026-12-05 对整体审查第 10 条说「按推荐」，定的是审查报告里的改后图：/mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png 第 10 行右边一格（另存在 /mnt/project-files/design/approved-mockups/account-check/01-signed-out-after.png）。

图下那句要求：「打开设置、App 回到前台、账号变化时各查一次；查不到时说原因，不一直转圈。」
现有的「打开系统设置」按钮保留：改后图是照代码重画的，漏画了它，实装时和强调色的「再查一次」链接一起留下。

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| account-check.signed-out | 设置 · 共享 · 没登录 iCloud | 云图标，「先登录 iCloud」，说明「…请在「系统设置 › Apple 账户」里登录，回到这里会自动刷新。」，下面是强调色的「再查一次」 | 2026-12-05 | /mnt/project-files/design/approved-mockups/account-check/01-signed-out-after.png | 11-11 | `MomentsUITests/MomentsSharingUITests/testAccountStatesShowReasonAndCheckAgainWithoutSpinning` |
