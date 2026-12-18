# iPhone · 篇章回忆放映模式（P-Slideshow SL3）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：iPhone 篇章阅读页封面右上玻璃按钮组新增「放映」按钮（0 秒即播）；放映视图跟随系统浅色暖纸 / 深色「夜里的纸」外观；默认播放「精选」15–25 张并支持一键切「全部」；冲印相纸框 + 双人回忆字幕（对方异语种接译文注脚）+ 3 首按需下载 CC0 轻配乐（遵循系统静音键、随时一键静音或换曲）+ 原生 AirPlay 投屏；轻点画面切换沉浸态与控制栏，左右滑切图，播完展示三张叠放相纸的温馨尾页。

<!-- approved: macos/Sources/MomentsPhone/ChapterRead/PhoneChapterSlideshowView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-slideshow.entry | 篇章封面 · 放映入口 | 封面右上玻璃按钮组新增强调色「放映」胶囊（与「筛选」「···」并排），点一下立刻开播；下滑收起时缩成圆形玻璃图标 | 2026-12-16 | mockups/1.1.0/P-Slideshow/05-iphone-entry-before-after.png | 04-05 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.playing | 竖屏放映 · 控制浮现 | 暖纸底色（深色自动切暖夜）+ 冲印相纸框（左下日期地点、右下张数）+ 双人回忆字幕卡（接译文注脚）+ 顶栏关闭/标题/AirPlay 与底部播放暂停、进度条、配乐静音、精选/全部玻璃栏 | 2026-12-16 | mockups/1.1.0/P-Slideshow/06-iphone-slideshow-light.png | 04-05 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.immersive | 竖屏放映 · 沉浸态 | 轻点画面或静置 3 秒收起顶底栏，底部留一句淡字轻提示「轻点屏幕呼出暂停、静音与 AirPlay 投屏」，照片与双人回忆安静呈现 | 2026-12-16 | mockups/1.1.0/P-Slideshow/06-iphone-slideshow-light.png | 04-05 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.end | 放映温馨尾页 | 播完不硬切黑屏：居中展示三张叠放相纸、篇章标题、日期天数与回忆统计、代表回忆引语卡，以及「返回篇章」与「再放一遍」 | 2026-12-16 | mockups/1.1.0/P-Slideshow/04-mac-slideshow-end.png | 04-05 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
