# iPhone · 设置

maple 12-03 23:14 认可手机样稿 v2，12-04 00:24 全部定稿（含写完回忆那段的新版）。
样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「一起记录」已改名「结伴的人」，「导出诊断文件」沿用 Mac 现行叫法「发送诊断…」）。

<!-- approved: macos/Sources/MomentsPhone/Settings/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-settings.main | 阶段 1 · 设置 | 点右上角头像从下面升起；左上玻璃 ×，标题「设置」；三块：「结伴的人」（对方头像、名字、「共享 N 个篇章」、右边「已加入」小标；「同步」右边「都已同步 · 刚刚」；下面一句 iCloud 说明）、「AI 整理回忆」（标题与占位行，真内容归 S5）、「关于」（版本、「发送诊断…」›）；最下一句「通知和语言跟着手机的系统设置走。」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A7-settings.png | 08-01 | `MomentsPhoneUITests/SettingsUITests/testSettingsShowsPartnerSyncAndAbout` |
| iphone-settings.ai | 阶段 1 · 设置 · AI 整理回忆 | 「写完回忆后让 AI 整理」开关（iOS 26 绿色新样式）、「模型 自定义 ›」、一句只发什么的说明 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A7-settings.png | 08-01, 08-03 | `MomentsPhoneUITests/SettingsAIS5UITests/testSettingsShowsAISectionAndModelSheetRespectsItem25` |
| iphone-settings.diagnostics | 阶段 1 · 设置 · 发送诊断 | 点「发送诊断…」先展示全文预览（只含版本、同步状态、数量和错误码，不含照片、回忆、地点、人脸、名字和路径），可发送或存为文件，失败时保留全文并可重试 | 2026-12-04 | /mnt/project-files/design/approved-mockups/send-diagnostics/03-preview.png | 08-02 | `MomentsPhoneUITests/SettingsUITests/testSendDiagnosticsShowsPreviewAndSurvivesFailedSend` |
| iphone-settings.person-bindings | 设置 · 人物自动发给谁 | 设置「回忆与日常」推入「人物自动发给谁」总表：恋人分组（附自动发绿色开关与 5 秒撤回说明）、其他人物分组（预选标与左滑解绑）、添加人物绑定入口，以及底部本机隐私与安全说明 | 2026-12-15 | /mnt/project-files/design/approved-mockups/iphone/screens/06-person-binding-auto-send.png | 08-04 | `MomentsPhoneUITests/SettingsUITests/testSettingsPersonBindingsGroupsAutoSendAddAndSwipeUnbind` |
