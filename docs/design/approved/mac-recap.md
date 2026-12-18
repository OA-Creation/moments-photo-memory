# Mac · 篇章「书架 | 回顾」与年度回顾（P-Recap R2a）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：Mac「篇章」顶栏加入原生分段切换 `书架 | 回顾`，年度回顾常驻「篇章 › 回顾」且可按年份切换；每年 12 月至次年 1 月在「书架」顶部轻浮一行可收起引导条（不进「最近」今天卡），其余月份不出现；三组自动专题留待 R2b，年度回忆册 PDF 留待 R3。

<!-- approved: macos/Sources/Moments/Timeline/YearRecapView.swift macos/Sources/Moments/Timeline/SmartCollectionsView.swift macos/Sources/Moments/Timeline/TripsScreen.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recap.shelf-switch-and-hint | 篇章 · 书架顶栏切换与 12–1 月轻引导条 | 顶栏居中原生 `书架 \| 回顾` 分段切换；12–1 月书架顶部一行暖纸轻引导条带「看看回顾 ›」与可收起关闭按钮（其余月份不出现，不进「最近」今天卡），书架首屏保持纯净 | 2026-12-16 | mockups/1.1.0/P-Recap/01-mac-chapters-before-after.png | 04-01 | `MomentsUITests/MomentsChaptersRecapUITests/testChaptersShelfRecapSwitchAndDecJanHintInChinese` |
| mac-recap.year-recap | 篇章 › 回顾 · 年度回顾阅读页 | 顶栏保持 `书架 \| 回顾` 并在多年份时提供年份切换；顶部暖纸主卡含「年度回顾 · 全本地生成」、大标题「我们的 YYYY」、一句话总结、四格统计（国家/城市/回忆/留言）与右侧 4:3 冲印年度封面；下方 4:3 冲印月度代表时刻纸卡，点击打开当天照片 | 2026-12-16 | mockups/1.1.0/P-Recap/02-mac-recap-detail.png | 04-11 | `MomentsUITests/MomentsChaptersRecapUITests/testChaptersShelfRecapSwitchAndDecJanHintInChinese` |
| mac-recap.smart-collections | 篇章 › 回顾 · 三组自动专题与专题网格页 | 年度回顾下方展示三组自动专题卡片（「我们俩同框」「两人都收藏」「写满故事」）含张数胶囊与暖纸封面；点卡片进入原生网格页，顶部提供返回「回顾」按钮与三组实时分段切换，按年份分节展示 4:3 冲印纸卡，点纸卡打开大图 | 2026-12-16 | mockups/1.1.0/P-Recap/03-mac-smart-collections.png | 04-12 | `MomentsUITests/MomentsChaptersRecapUITests/testSmartCollectionsAndShareSuggestionBannerInChinese` |
| mac-recap.share-suggestion | 篇章 › 书架 · 旅行同框共享建议单槽位横幅（#22 一期） | 未共享旅行经端侧人脸识别达到门槛（≥ 2 张或 ≥ 15% 含恋人/同框）时，在书架顶部单槽位浮现安静暖纸 `PaperBanner` 提议共享，写明「仅在本机人脸识别发现同框，点确认后才会同步给对方」，配「不用」与「共享这一篇」；点「不用」记入 `LocalDecision` 永久不再打扰 | 2026-12-16 | mockups/1.1.0/P-Recap/01-mac-chapters-before-after.png | — 依赖已配置「我/恋人」关系、同框未共享旅行与可用共享，由界面测试单独钉住 | `MomentsUITests/MomentsChaptersRecapUITests/testSmartCollectionsAndShareSuggestionBannerInChinese` |
