# Mac · 篇章「书架 | 回顾」与年度回顾（P-Recap R2a）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：Mac「篇章」顶栏加入原生分段切换 `书架 | 回顾`，年度回顾常驻「篇章 › 回顾」且可按年份切换；每年 12 月至次年 1 月在「书架」顶部轻浮一行可收起引导条（不进「最近」今天卡），其余月份不出现；三组自动专题留待 R2b，年度回忆册 PDF 留待 R3。

<!-- approved: macos/Sources/Moments/Timeline/YearRecapView.swift macos/Sources/Moments/Timeline/TripsScreen.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recap.shelf-switch-and-hint | 篇章 · 书架顶栏切换与 12–1 月轻引导条 | 顶栏居中原生 `书架 \| 回顾` 分段切换；12–1 月书架顶部一行暖纸轻引导条带「看看回顾 ›」与可收起关闭按钮（其余月份不出现，不进「最近」今天卡），书架首屏保持纯净 | 2026-12-16 | mockups/1.1.0/P-Recap/01-mac-chapters-before-after.png | 04-01 | `MomentsUITests/MomentsChaptersRecapUITests/testChaptersShelfRecapSwitchAndDecJanHintInChinese` |
| mac-recap.year-recap | 篇章 › 回顾 · 年度回顾阅读页 | 顶栏保持 `书架 \| 回顾` 并在多年份时提供年份切换；顶部暖纸主卡含「年度回顾 · 全本地生成」、大标题「我们的 YYYY」、一句话总结、四格统计（国家/城市/回忆/留言）与右侧 4:3 冲印年度封面；下方 4:3 冲印月度代表时刻纸卡，点击打开当天照片 | 2026-12-16 | mockups/1.1.0/P-Recap/02-mac-recap-detail.png | 04-11 | `MomentsUITests/MomentsChaptersRecapUITests/testChaptersShelfRecapSwitchAndDecJanHintInChinese` |
