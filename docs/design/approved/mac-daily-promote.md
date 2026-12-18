# Mac · 日常收进篇章弹窗（S4-promote）

maple 2026-12-16 定稿：点本人日常卡片上的「＋ 收进篇章」后，Mac 端弹出暖纸 `PaperSheet`，顶部放 44×44 本人日常缩略图与日期/摘要（本人日常不放「来自某某」），主体先列「按日期推荐」再列「近期篇章」和内联展开式「新篇章…」，每行带 40×40 篇章封面、日期范围与「结伴的篇章 / 仅自己」，底栏放「取消」和动态主按钮「收进「篇章名」」，全程零警告条；收进后卡片原地变为鼠尾草绿「✓ 已收进「篇章名」」，点击直达该篇章。

<!-- approved: macos/Sources/Moments/Recent/MacDailyPromoteSheet.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-daily-promote.sheet | 最近页 · 日常收进篇章暖纸弹窗 | 暖纸 `PaperSheet`（标题「收进篇章」），顶部 44×44 本人日常缩略图与日期/摘要（无「来自某某」），「按日期推荐」与「近期篇章」分组（每行 40×40 封面 + 名称 + 日期范围与「结伴的篇章 / 仅自己」+ 赤陶单选勾），底部内联展开「新篇章…」输入框，底栏「取消」与动态赤陶主按钮「收进「%@」」，零警告条 | 2026-12-16 | /mnt/project-files/design/1.1.0/S4-promote/01-promote-sheet-iphone-mac.png | 16-03 | `MomentsUITests/MomentsDailyPromoteUITests/testPromoteOwnDailyMomentViaSheetAndNavigateToChapter` |
