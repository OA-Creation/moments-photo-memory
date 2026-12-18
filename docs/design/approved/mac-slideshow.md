# Mac · 篇章回忆放映模式（P-Slideshow SL2）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：Mac 篇章详情页提供 0 秒即播的「放映回忆」入口（与需等待的 AI 动画清楚区分）；默认暖纸浅色并在放映顶栏补一枚「关灯」切换（暖纸 ↔ 暖夜）；默认播放「精选」15–25 张并支持一键切「全部」；按双人回忆字数自适应停留时长、接跨语言译文注脚、3 首按需下载 CC0 轻配乐与静音、原生 AirPlay 投屏、静置 3 秒沉浸隐去顶底栏、以及三张叠放相纸的温馨尾页。

<!-- approved: macos/Sources/Moments/Timeline/MacChapterSlideshowView.swift macos/Sources/Moments/Timeline/TripsScreen.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-slideshow.entry | 篇章详情 · 放映入口 | 篇章详情顶栏新增强调色「放映回忆」按钮，「更多」菜单首项同步提供「放映回忆」，与回忆册和 AI 动画清楚区分 | 2026-12-16 | mockups/1.1.0/P-Slideshow/01-mac-entry-before-after.png | — 新增放映入口，发版巡检待后续补充 | `MomentsUITests/MomentsChapterSlideshowUITests/testChapterSlideshowPlayLightsOffAndEndPageInChinese` |
| mac-slideshow.playing | 全屏暖纸放映与顶栏关灯切换 | 暖纸全窗底色 + 冲印白边相纸框（左下日期地点、右下张数）+ 双人回忆字幕卡片（对方异语种接译文注脚）+ 顶栏「结束放映」、标题节奏副行、「关灯 / 开灯」切换与范围徽标 | 2026-12-16 | mockups/1.1.0/P-Slideshow/02-mac-slideshow-playing.png | — 新增全屏放映，发版巡检待后续补充 | `MomentsUITests/MomentsChapterSlideshowUITests/testChapterSlideshowPlayLightsOffAndEndPageInChinese` |
| mac-slideshow.controls | 底部控制浮条、配乐与 AirPlay | 底部悬浮胶囊含上一张 / 暂停播放 / 下一张、进度条、精选/全部范围切换、背景轻配乐与静音选单、原生 AirPlay 投屏；静置 3 秒后顶底栏自动淡出进沉浸态 | 2026-12-16 | mockups/1.1.0/P-Slideshow/03-mac-slideshow-immersed.png | — 新增全屏放映，发版巡检待后续补充 | `MomentsUITests/MomentsChapterSlideshowUITests/testChapterSlideshowPlayLightsOffAndEndPageInChinese` |
| mac-slideshow.end | 放映温馨尾页 | 播完不硬切黑屏：居中展示三张叠放相纸、篇章标题、日期天数与回忆统计、代表回忆引语卡，以及「返回篇章」与「再放一遍」 | 2026-12-16 | mockups/1.1.0/P-Slideshow/04-mac-slideshow-end.png | — 新增全屏放映，发版巡检待后续补充 | `MomentsUITests/MomentsChapterSlideshowUITests/testChapterSlideshowPlayLightsOffAndEndPageInChinese` |
