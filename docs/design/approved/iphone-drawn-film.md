# 用自己的 AI 画篇章动画（iPhone）

<!-- approved: macos/Sources/MomentsPhone/DrawnFilm/*.swift macos/Sources/Moments/DrawnFilm/DrawnFilmParts.swift macos/Sources/Moments/DrawnFilm/DrawnFilmWords.swift -->

maple 2026-12-23 同意照新方案的样稿做。网页样稿是 https://claude.ai/artifact/XZo7mfRSsmnRKW1bhXQxMB ，下面的图是从它截的。
App 里和样稿不同、还在等 maple 答复的地方不写进来，写在项目文件夹 `handoff/chapter-film-v2/ui-choices.md`：
现成的改法、画好后的那句话、画的时候的「停下」、第一次连 AI 的页面、开始前没有「取消」、费用的说法、声音和总段数、封面上按钮的位置。他答了再补。两端共用的零件（`DrawnFilmParts.swift`）和文字（`DrawnFilmWords.swift`）两份清单都管，改它时两份都要对照。

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-drawn-film.ask | 开始前 · 说明 | 整页；标题「把「篇章名」画成动画」；和 Mac 一样的四行：「发给 AI」「不会发」「要多久」「费用」；下面强调色的「开始画」 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/iphone-02-ask.png | 12-01 | `MomentsPhoneUITests/DrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| iphone-drawn-film.drawing | 边画边看 | 从上到下：画面，播放、进度条和时间，一排放得下四张的段落小图，「想改哪里，说一句」，「画风」；底部一条深一点的底带，说画好了几段 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/iphone-03-drawing.png | 12-02 | `MomentsPhoneUITests/DrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| iphone-drawn-film.done | 画好了 | 底带里一行：左边「画好了，能一直留着。」，右边强调色的「存成视频」 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/iphone-04-done.png | 12-03 | `MomentsPhoneUITests/DrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| iphone-drawn-film.change | 画好了 · 改一句 | 输入框和右边的「改」一样高，约 44 点；小标题和「画风」一样大 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/iphone-04-done.png | 12-03 | `MomentsPhoneUITests/DrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
| iphone-drawn-film.looks | 画好了 · 换画风 | 四张小图排成一行：绘本、剪纸、像素、粉笔，选中的有红框；点一下就换 | 2026-12-23 | /mnt/project-files/design/approved-mockups/drawn-film/iphone-04-done.png | 12-03 | `MomentsPhoneUITests/DrawnFilmUITests/testAChapterBecomesAFilmAndOneSentenceChangesIt` |
