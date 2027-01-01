# iPhone · 日常快发、收件人与小群

maple 2026-12-15 拍板定稿方案 A 日常快发（组合液态玻璃发送键、30 分钟默认收件人回落「我们俩」、5 秒客户端真撤回、横排多选收件人面板与独立小群隐私承诺）。
样稿：`6-share-recents/01-recents-to-send-flow.png`、`02-recipient-sheet-and-button.png`、`06-person-binding-auto-send.png`。
maple 2027-01-01 定：「新建小群」的入口（头像条里的虚线圆、操作行第一行）先藏起来，开关是 `NewCircleFlag`；已有的小群照常显示。下面的样子不变，重新打开时照它对。
文案以 `docs/design/copy.md` 第 4 节为准（全量三语存于 `Recent.xcstrings`）。

<!-- approved: macos/Sources/MomentsPhone/Recent/RecipientPickerSheet.swift macos/Sources/MomentsPhone/Recent/CircleManageSheet.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-daily.composer | 快发写作态 · 组合发送键 | 全屏看图打字态右上角展示「收件人头像胶囊 + 赤陶纸飞机」组合液态玻璃件，底部写字胶囊附「5 秒撤回 · 不归入篇章」轻提示 | 2026-12-15 | 6-share-recents/01-recents-to-send-flow.png | 11-01 | `MomentsPhoneUITests/DailySendUITests/testQuickSendRecipientPickerOnlyMeMorphAndUndoBanner` |
| iphone-daily.recipient-picker | 收件人多选面板 | 原生 `PhoneNavigationSheet` 底部面板：顶行「最近联系 · 可多选」与已选数，60 pt 横排圆头像条（我们俩默认、最近小群、虚线 `＋ 新建小群`），分组操作行（新建小群或邀请好友、用系统分享发送给其他朋友、「仅自己保存」；照片在结伴的篇章里或说不准时这一行写「只留在照片下面」），底部赤陶动态主按钮 | 2026-12-15 | 6-share-recents/02-recipient-sheet-and-button.png | 11-02 | `MomentsPhoneUITests/DailySendUITests/testQuickSendRecipientPickerOnlyMeMorphAndUndoBanner` |
| iphone-daily.create-circle | 新建日常小群面板 | 原生 `PhoneNavigationSheet`：小群名字输入框、鼠尾草绿盾牌隐私隔离承诺（看不到私密篇章与资料库，抹除定位坐标与拍摄参数）、底部「建好小群并发送」赤陶主按钮 | 2026-12-15 | 6-share-recents/02-recipient-sheet-and-button.png | 11-03 | `MomentsPhoneUITests/DailySendUITests/testCreateNewCircleFromRecipientPickerAndMultiSelect` |
| iphone-daily.undo-banner | 发出后 5 秒真撤回条 | 发出后回到页面，底栏上方凝出暖纸玻璃撤回条：收件人叠头像、「已发给「…」」、等宽倒计时秒数、「撤回」胶囊与底部赤陶进度细线；点撤回 0 字节发包并恢复原草稿 | 2026-12-15 | 6-share-recents/01-recents-to-send-flow.png | 11-04 | `MomentsPhoneUITests/DailySendUITests/testQuickSendRecipientPickerOnlyMeMorphAndUndoBanner` |
| iphone-daily.dark | 深色外观 · 快发与收件人面板 | 夜里的暖棕黑玻璃面板、白天赤陶发送圆钮与深色撤回条 | 2026-12-15 | 6-share-recents/02-recipient-sheet-and-button.png | 11-02 | — 发版巡检自动拍深色总览图，人看对照 |
