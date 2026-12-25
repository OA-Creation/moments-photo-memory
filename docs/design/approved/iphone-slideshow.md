# iPhone · 篇章回忆放映模式（P-Slideshow SL3）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：iPhone 篇章阅读页封面右上玻璃按钮组新增「放映」按钮（0 秒即播）；放映视图跟随系统浅色暖纸 / 深色「夜里的纸」外观；默认播放「精选」15–25 张并支持一键切「全部」；冲印相纸框 + 双人回忆字幕（对方异语种接译文注脚）+ 3 首按需下载 CC0 轻配乐（遵循系统静音键、随时一键静音或换曲）+ 原生 AirPlay 投屏；轻点画面切换沉浸态与控制栏，左右滑切图，播完展示三张叠放相纸的温馨尾页。

maple 2026-12-25 定稿（「就这样做」）：放映里可以导入自己的音乐，歌从系统的选文件窗口选（包括 iCloud 云盘），只存在这台设备上，记住上次选的歌。

<!-- approved: macos/Sources/MomentsPhone/ChapterRead/PhoneChapterSlideshowView.swift macos/Sources/MomentsPhone/ChapterRead/PhoneSlideshowSongsSheet.swift macos/Sources/Moments/Timeline/SlideshowSongRows.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-slideshow.entry | 篇章封面 · 放映入口 | 封面右上玻璃按钮组新增强调色「放映」胶囊（与「筛选」「···」并排），点一下立刻开播；下滑收起时缩成圆形玻璃图标 | 2026-12-16 | mockups/1.1.0/P-Slideshow/05-iphone-entry-before-after.png | 04-06 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.playing | 竖屏放映 · 控制浮现 | 暖纸底色（深色自动切暖夜）+ 冲印相纸框（左下日期地点、右下张数）+ 双人回忆字幕卡（接译文注脚）+ 顶栏关闭/标题/AirPlay 与底部播放暂停、进度条、配乐静音、精选/全部玻璃栏 | 2026-12-16 | mockups/1.1.0/P-Slideshow/06-iphone-slideshow-light.png | 04-06 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.immersive | 竖屏放映 · 沉浸态 | 轻点画面或静置 3 秒收起顶底栏，底部留一句淡字轻提示「轻点屏幕呼出暂停、静音与 AirPlay 投屏」，照片与双人回忆安静呈现 | 2026-12-16 | mockups/1.1.0/P-Slideshow/06-iphone-slideshow-light.png | 04-06 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.end | 放映温馨尾页 | 播完不硬切黑屏：居中展示三张叠放相纸、篇章标题、日期天数与回忆统计、代表回忆引语卡，以及「返回篇章」与「再放一遍」 | 2026-12-16 | mockups/1.1.0/P-Slideshow/04-mac-slideshow-end.png | 04-06 | `MomentsPhoneUITests/ChapterSlideshowUITests/testChapterSlideshowEntryPlaybackImmersiveAndEndPageInChinese` |
| iphone-slideshow.own-music-menu | 音乐菜单 · 自己的音乐 | 「背景轻配乐」三首下面一条线、一组「我的音乐」（有歌才出现，选中的打勾），再一条线、「导入音乐…」和「管理我的音乐…」（有歌才出现），最后一条线、「静音（仅看画面）」；胶囊上写歌名；深色时菜单跟着变深 | 2026-12-25 | /mnt/project-files/design/slideshow-own-music-2026-12-25/03-iPhone.png | 04-10 | `MomentsPhoneUITests/ChapterSlideshowUITests/testOwnMusicIsPickedRenamedAndRemoved` |
| iphone-slideshow.own-music-list | 我的音乐 | 半屏面板：左上「+」、中间「我的音乐」、右上打勾；每首歌一行（音符、歌名、时长、「···」），下面一句「存在这台 iPhone 上，不会分享给对方。」 | 2026-12-25 | /mnt/project-files/design/slideshow-own-music-2026-12-25/03-iPhone.png | 04-11 | `MomentsPhoneUITests/ChapterSlideshowUITests/testOwnMusicIsPickedRenamedAndRemoved` |
| iphone-slideshow.own-music-remove | 我的音乐 · 移除前确认 | 先问「移除「歌名」？」，写明「只从 Moments 里移除，你的原文件还在。」，两个选择：取消、移除 | 2026-12-25 | /mnt/project-files/design/slideshow-own-music-2026-12-25/04-少见的情况.png | 04-12 | `MomentsPhoneUITests/ChapterSlideshowUITests/testOwnMusicIsPickedRenamedAndRemoved` |
| iphone-slideshow.own-music-failed | 这首歌没能导入 | 标题「这首歌没能导入」，一句话说清原因（可能有版权保护或文件坏了 / 还没从 iCloud 下载下来），一个「好」；原来的音乐继续放 | 2026-12-25 | /mnt/project-files/design/slideshow-own-music-2026-12-25/04-少见的情况.png | 04-13 | — 系统的选文件窗口不能自动点，由单元测试 `SlideshowOwnMusicTests` 和巡检看 |
| iphone-slideshow.own-music-importing | 正在导入 | 照片照放，音乐那一枚胶囊写「正在导入…」，前面一个小转圈 | 2026-12-25 | /mnt/project-files/design/slideshow-own-music-2026-12-25/04-少见的情况.png | — 只在下载或复制的一会儿出现 | — 同上，由单元测试看状态 |
