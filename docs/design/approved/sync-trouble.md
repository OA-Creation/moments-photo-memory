# 同步出错时怎么说

maple 2026-12-05 对整体审查第 11 条说「按推荐」，定的是审查报告里的改后图：/mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png 第 11 行右边一格（每个状态另截了一张，在 /mnt/project-files/design/approved-mockups/sync-trouble/）。
外观按 #330：自己会好的错是钟、不给按钮；要人去管的错是强调色三角，旁边「发送诊断…」。

图下那句「下一次自动同步成功就清掉」：成功指 iCloud 真回了话（读到共享区、存下或删掉一条、直接读到底），没有推送时 CKSyncEngine 的「取」不问服务器，不算；iCloud 忙和别的错要同一种（取或发）成功才清。提示挂着时 App 自己隔一阵再同步一次（30 秒起，越隔越久，最多 5 分钟），不用人按；退出了 iCloud 要等人登录，只剩发出时被 iCloud 拒掉的错要等下一次发出，这两种不自己试。
「原话放进诊断」：发送诊断定稿（send-diagnostics.md）写明诊断里只有「最近的错误代码」、不含文件路径，CloudKit 的原话可能带文件路径和账号、记录的编号，所以诊断里只放错误的域和码（`DiagnosticSanitizer`），页面上也不出现原话；这一点问过 maple，回答见第 11 条的 PR。

<!-- approved: macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| sync-trouble.waiting | 设置 · 共享 · 同步：没联网 | 「同步」一节一行：钟，「没联网。改动先存在这台 Mac 上，联网后自动同步。」，没有按钮 | 2026-12-05 | /mnt/project-files/design/approved-mockups/sync-trouble/01-offline-waiting.png | 11-05 | `MomentsUITests/MomentsSharingUITests/testSyncProblemsSayWhatHappenedAndWhatComesNext` |
| sync-trouble.problem | 设置 · 共享 · 同步：这台 Mac 退出了 iCloud | 强调色三角，「这台 Mac 退出了 iCloud，同步停了。登录后回到这里会自动接上。」，右边只有「发送诊断…」 | 2026-12-05 | /mnt/project-files/design/approved-mockups/sync-trouble/02-signed-out-problem.png | 11-06 | `MomentsUITests/MomentsSharingUITests/testSyncProblemsSayWhatHappenedAndWhatComesNext` |
