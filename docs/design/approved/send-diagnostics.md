# 一键发送诊断

maple 2026-12-04 在决定卡上点「按样稿合并」，做进 #288。样稿：/mnt/project-files/archive/design/send-diagnostics-2026-12-03/mock.html（整张图 mock.png），每个状态另截了图。

<!-- approved: macos/Sources/Moments/Settings/SendDiagnosticsSheet.swift macos/Sources/Moments/Settings/AboutSettingsSection.swift macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| send-diagnostics.entry | 设置 · 关于 | 「诊断」一行有两个按钮「导出诊断…」「发送诊断…」，下面一行小字说诊断里有什么、没有什么 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/01-settings-about.png | 09-03 | `MomentsUITests/MomentsSaveProblemUITests/testSettingsShowsTheVersionAndDiagnostics` |
| send-diagnostics.sync-error | 设置 · 共享 · 同步出错时 | 出错的那一行旁边直接有「发送诊断…」，不用去关于里找；正常时不显示 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/02-sync-error.png | 11-07 | `MomentsUITests/MomentsSharingUITests/testSyncProblemsSayWhatHappenedAndWhatComesNext` |
| send-diagnostics.preview | 点了「发送诊断…」 | 先把要发出的全文给人看（能滚动），上面一句说不含照片、回忆文字、地点、人脸、名字和文件路径；按钮「存为文件…」「取消」「发送」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/03-preview.png | 10-01 | `MomentsUITests/MomentsSaveProblemUITests/testSendDiagnosticsShowsTheReportFirstAndSurvivesAFailedSend` |
| send-diagnostics.sent | 发送成功 | ✓「已发送」和一个编号，「复制编号」「好」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/04-sent.png | — 巡检不真的发送 | — 测试版没有中转站地址，发不出去；真发送等正式版人看 |
| send-diagnostics.failed | 没发出去 | 一行原因（比如网络连不上，可以稍后重试或存成文件），全文还在，按钮「存为文件…」「取消」「重试」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/05-failed.png | — 巡检不真的发送 | `MomentsUITests/MomentsSaveProblemUITests/testSendDiagnosticsShowsTheReportFirstAndSurvivesAFailedSend` |
| send-diagnostics.privacy-entry | 设置 · 关于 | 「资料库位置」和「诊断信息」之间有一行「隐私」，按钮「隐私说明…」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/privacy-policy/mac-zh.png | 09-07 | `MomentsUITests/MomentsSaveProblemUITests/testSettingsShowsTheVersionAndDiagnostics` |
| send-diagnostics.privacy-sheet | 点了「隐私说明…」 | 一张纸，标题「隐私说明」，一段一个小标题，能往下滚，右下角「完成」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/privacy-policy/mac-zh.png | 09-08 | `MomentsUITests/MomentsSaveProblemUITests/testSettingsShowsTheVersionAndDiagnostics` |
