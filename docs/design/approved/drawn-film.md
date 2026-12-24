# 用自己的 AI 画篇章动画（Mac）

<!-- approved: macos/Sources/Moments/DrawnFilm/MacDrawnFilm.swift macos/Sources/Moments/DrawnFilm/DrawnFilmParts.swift macos/Sources/Moments/DrawnFilm/DrawnFilmWords.swift -->

maple 2026-12-23 同意照新方案的样稿做。网页样稿是 https://claude.ai/artifact/XZo7mfRSsmnRKW1bhXQxMB ，下面的图是从它截的。
App 里和样稿不同、还在等 maple 答复的地方不写进来，写在项目文件夹 `handoff/chapter-film-v2/ui-choices.md`：
现成的改法、画好后的那句话、画的时候的「停下」、第一次连 AI 的页面、费用的说法、声音和总段数、关闭键的位置、篇章页顶上按钮的样子。他答了再补。

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| drawn-film.ask | 开始前 · 说明 | 标题「把「篇章名」画成动画」；四行：「发给 AI」几张缩小的照片、几条回忆、日期、大概地点、照片里是谁；「不会发」原图、视频、准确位置；「要多久」；「费用」算在你的 AI 账号上；右下「取消」和强调色的「开始画」 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/mac-02-ask.png | 09g-01 | `MomentsUITests/MomentsDrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| drawn-film.drawing | 边画边看 | 画好的先播；左边画面，下面播放、进度条、时间和一排段落小图，正在播的一段有红框；右边「想改哪里，说一句」和「画风」；底部说画好了几段 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/mac-03-drawing.png | 09g-03 | `MomentsUITests/MomentsDrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| drawn-film.done | 画好了 | 画面的左右和进度条、段落条对齐，右栏约占五分之二；底部左边「画好了，能一直留着。」，最右边强调色的「存成视频」 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/mac-04-done.png | 09g-04 | `MomentsUITests/MomentsDrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| drawn-film.change | 画好了 · 改一句 | 输入框（「比如：猫再胖一点」）和右边的「改」；说一句就改，改完能换回来 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/mac-04-done.png | 09g-04 | `MomentsUITests/MomentsDrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| drawn-film.looks | 画好了 · 换画风 | 四张小图排成一行：绘本、剪纸、像素、粉笔，用的是这部动画自己的画面，选中的有红框；点一下就换 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/mac-04-done.png | 09g-04 | `MomentsUITests/MomentsDrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
