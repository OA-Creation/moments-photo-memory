# iPhone · 篇章阅读页

maple 12-03 23:14 认可手机样稿 v2，12-04 00:24 全部定稿（含写完回忆那段的新版）。样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。封面头部与 Mac 的 `docs/design/approved/chapter-open.md` 保持一致，文案以 `docs/design/copy.md` 第 4 节的现行叫法为准。

<!-- approved: macos/Sources/MomentsPhone/ChapterRead/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-chapter-read.top | 阶段 1 · 打开篇章 | 顶上整张封面铺满到屏幕最上沿，篇章名（大字）和「日期 · N 天 · N 张」压在照片上；右下玻璃标：两人头像 +「共享中」；左上返回、右上「筛选」都是浮在照片上的玻璃按钮 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4-chapter-read.png | 04-01 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.days | 阶段 1 · 往下读 | 封面下先是整个篇章的回忆（「— 名字 · 整趟旅行」），再按天：「11月29日 周日」+ 小字「地点 · N 张」、这一天的回忆（「— 我」），然后照片大图和每张下面两个人的回忆；地图那一块阶段 3 才有 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4-chapter-read.png | 04-01 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.scrolled | 阶段 1 · 往下滑的时候 | 封面收起、篇章名缩到顶上小标题；每张照片下「地点 时间」、我的回忆、对方的留言（缩进、带名字和日期）和「回复」；底栏缩成左下角一个小圆，空出来的地方是一条「写下 某月某日…」，读到哪天写哪天；往回一滑恢复 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4b-chapter-read-scrolled.png | 04-02 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.dark | 阶段 1 · 深色 | 封面照片不变暗；地图深色底、路线仍是赤陶色（调亮） | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N3-dark-chapter-read.png | 04-01 | — 外观颜色需在深色巡检截图中人工对照 |
