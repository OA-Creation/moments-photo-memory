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
| iphone-settings.sharing-invited | 设置 › 共享 · 已发出邀请等待态 | 设置页「结伴的人」推入「共享」二级页：顶部对方占位头像、「已发出邀请」标题与「等待接受」胶囊、引导说明与「撤回邀请」（走温和二次确认）、已选结伴的篇章列表与单篇「不再共享…」、同步状态行 | 2026-12-18 | /mnt/project-files/design/1.1.0/P-PhoneShare/index.html | 08-06 | `MomentsPhoneUITests/SettingsUITests/testSettingsInvitedStateShowsWaitingPillAndWithdrawAction` |
| iphone-settings.sharing-owner | 设置 › 共享 · 拥有者管理页 | 对方头像、名字与加入时间、「已加入」胶囊、同步状态行；「结伴的篇章 · N」列表配缩略图、日期与张数及单篇「不再共享…」二次确认（复用 Mac 措辞并改「这台 iPhone」）；底部「停止共享」与温和二次确认，停后回到未共享态 | 2026-12-18 | /mnt/project-files/design/1.1.0/P-PhoneShare/index.html | 08-07 | `MomentsPhoneUITests/SettingsUITests/testSettingsOwnerSharingSubpageListsSharedChaptersUnsharesAndStopsSharing` |
| iphone-settings.sharing-partner | 设置 › 共享 · 对方管理页与离线退出保护 | 拥有者头像与「%@ 和你共享了 N 个篇章」标题、「已加入」胶囊、权限说明（含对方可给篇章起只有自己看得到的名字，原名与封面由对方整理）、同步行、「收到的篇章 · N」预览图清单与底部「退出共享」；有未同步改动时弹「还有 N 条改动没发出去」三选确认（「先同步再退出」/「仍然退出（这 N 条不发了）」/「取消」），离线时弹「要联网才能退出共享」拦阻并保留本机篇章与未同步改动 | 2026-12-18 | /mnt/project-files/design/1.1.0/P-PhoneShare/index.html | 08-08 | `MomentsPhoneUITests/SettingsUITests/testSettingsPartnerLeaveShowsUnsentCountAndBlocksOffline` |
