# 打开篇章（Mac）

maple 2026-12-06 和「对照以前定过的样稿补清单」线程对齐后定下：Mac 篇章页照手机版样稿（v2 第 3 屏）做，打开和关上的动画用 12-04 定稿那套（`docs/design/motion.md` 6.2）。样稿：`/mnt/project-files/design/mac-chapter-open-2026-12-06/`（单文件网页 `样稿.html` 和两张截图）。封面默认挑哪张另行处理，不在这份清单里。

<!-- approved: macos/Sources/Moments/Timeline/TripsScreen.swift macos/Sources/Moments/Timeline/ChapterFlight.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| chapter-open.cover | 篇章页 · 刚打开 | 封面照片从窗口最上沿开始，标题栏不再是一条单独的底色，返回和「更多」浮在照片上；封面约占窗口高度四成、最高 360 点；照片下半截压暗，上面是篇章名（大字）和日期、天数、张数；标题栏里不再重复篇章名 | 2026-12-06 | /mnt/project-files/design/mac-chapter-open-2026-12-06/01-打开篇章-建议.png | 04-05 | `MomentsUITests/MomentsUITests/testChapterCoverGrowsOutOfItsCardAndBack` |
| chapter-open.together | 篇章页 · 结伴的篇章刚打开 | 封面右下角是两人的头像叠在一起和「共享中」 | 2026-12-06 | /mnt/project-files/design/mac-chapter-open-2026-12-06/01-打开篇章-建议.png | — 巡检里的篇章不是结伴的 | `MomentsUITests/MomentsUITests/testChapterCoverGrowsOutOfItsCardAndBack` |
| chapter-open.scrolled | 篇章页 · 往下读 | 封面跟着内容往上滚走（照片比文字慢一点）；滚过以后顶上是纸色标题条，写篇章名和日期、天数，返回和「更多」在条上；滚回顶上又是封面 | 2026-12-06 | /mnt/project-files/design/mac-chapter-open-2026-12-06/02-往下读-建议.png | 04-06 | `MomentsUITests/MomentsUITests/testChapterCoverGrowsOutOfItsCardAndBack` |
| chapter-open.motion | 篇章页 · 打开和关上的那一下 | 点篇章卡：卡上最前面那张照片放大成封面，白边褪掉；垫着的两张向两边让开、多转一点、淡出；正文稍晚从下面升上来；篇章名和日期再晚一点在照片上浮出来。返回：封面缩回卡上，那两张稍后回来。减弱动态效果时只淡入淡出 | 2026-12-04 | /mnt/project-files/design/motion-2026-12-03/04-打开篇章.gif | — 巡检拍不到动画；ui-tests.yml 只跑这个测试时逐帧存图 | `MomentsUITests/MomentsUITests/testChapterCoverGrowsOutOfItsCardAndBack` |
