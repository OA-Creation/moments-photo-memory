# iPhone · 篇章阅读页

maple 12-03 23:14 认可手机样稿 v2，12-04 00:24 全部定稿（含写完回忆那段的新版）。样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。封面头部与 Mac 的 `docs/design/approved/chapter-open.md` 保持一致，文案以 `docs/design/copy.md` 第 4 节的现行叫法为准。

2026-12-12 maple 拍板改为系统原生组件：篇章里的筛选面板和长按照片的菜单都用系统的（`.native-` 开头的几行）。面板底色不在其中，仍是玻璃上铺纸色。

<!-- approved: macos/Sources/MomentsPhone/ChapterRead/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-chapter-read.top | 阶段 1 · 打开篇章 | 顶上整张封面铺满到屏幕最上沿，篇章名（大字）和「日期 · N 天 · N 张」压在照片上；右下玻璃标：两人头像 +「共享中」；左上返回、右上「筛选」都是浮在照片上的玻璃按钮 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4-chapter-read.png | 04-01 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.days | 阶段 1 · 往下读 | 封面下先是整个篇章的回忆（「— 名字 · 整趟旅行」），再按天：「11月29日 周日」+ 小字「地点 · N 张」、这一天的回忆（「— 我」），然后照片大图和每张下面两个人的回忆；地图那一块阶段 3 才有 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4-chapter-read.png | 04-01 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.scrolled | 阶段 1 · 往下滑的时候 | 封面收起、篇章名缩到顶上小标题；每张照片下「地点 时间」、我的回忆、对方的留言（缩进、带名字和日期）和「回复」；底栏缩成左下角一个小圆，空出来的地方是一条「写下 某月某日…」，读到哪天写哪天；往回一滑恢复 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A4b-chapter-read-scrolled.png | 04-02 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadCoverDaysScrollAndOpensPhoto` |
| iphone-chapter-read.dark | 阶段 1 · 深色 | 封面照片不变暗；地图深色底、路线仍是赤陶色（调亮） | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N3-dark-chapter-read.png | 04-01 | — 外观颜色需在深色巡检截图中人工对照 |
| iphone-chapter-read.native-photo-menu | 2026-12-12 · 长按照片 | 长按照片不进写作页，出系统菜单：「收藏」或「取消收藏」，「设为封面」（是封面时灰色「当前封面」，有手动封面时还有「用自动封面」），连拍的展开或收起；菜单上方浮起整张照片，按它自己的长宽比；点按照样进写作页，从左边缘滑照样返回 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d6_chapter_card_after_light.png（照片那张对比页没出图，按卡片同样的做法） | 04-04 | `MomentsPhoneUITests/ChapterReadUITests/testLongPressOnChapterPhotoShowsMenuAndTapStillOpensPhoto` |
| iphone-chapter-read.native-filter | 2026-12-12 · 篇章筛选面板 | 和「篇章」的筛选面板一样：系统标题栏（左上关闭、中间「筛选」、有筛选时右上「重置」），「回忆」「类型」是系统分段控件，人物、日期、地点在面板里推入子页、能从左边缘滑回；底仍是玻璃上铺纸色 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d3_filter_main_after_light.png | 04-03 | `MomentsPhoneUITests/ChapterReadUITests/testChapterReadFilterSheetFiltersPhotos` |
| iphone-chapter-read.search-locate | 2026-12-16 · 搜词进篇章定位条（#18） | 从「篇章」搜索结果点进篇章时顶部直接展示内联标题栏与一行赤陶浅底定位条「关于「关键词」的 N 张 · 查看全部」，下方仅列出命中照片的暖纸卡片（缩略图 + 作者/日期地点 + 高亮命中词的回忆片段）；点卡片进看图页，点「查看全部」原地展开整篇；浅深外观自适应 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-iOS-Top/04-search-into-chapter.png | 04-01 | `MomentsPhoneUITests/ChaptersUITests/testSearchIntoChapterShowsLocateBarHighlightedPhotoAndShowAll` |
| iphone-chapter-read.route-card | 2026-12-16 · 篇章小路线卡（#28） | 封面与整篇回忆下方嵌一张紧凑圆角地图卡片（高 122–148 pt），以暖纸/暖夜底配调亮赤陶虚线展示标号站点路线，底行显示「站点 → 站点」与当前选中站点的天数张数，点站点可切换高亮并定位当天，右上角「展开地图 ↗」可放大 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Map/03-chapter-route-card-before-after.png | 04-01 | `MomentsPhoneUITests/ChapterReadUITests/testChapterRouteCardVisibleSwitchesStopAndExpandsLargeMap` |
| iphone-chapter-read.route-map | 2026-12-16 · 篇章小路线展开大图（#28） | 轻点篇章小路线卡或右上角「展开地图 ↗」以系统缩放过渡展开全屏交互式地图，沿赤陶虚线标出顺序站点，顶栏浮玻璃关闭与「全部」复位，底卡可切换站点并一键「跳到当天」；浅深外观自适应 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Map/05-iphone-map-dark.png | 04-05 | `MomentsPhoneUITests/ChapterReadUITests/testChapterRouteCardVisibleSwitchesStopAndExpandsLargeMap` |
| iphone-chapter-read.stamps-blind-box | 2026-12-16 · 篇章阅读心意小印与盲盒轻遮罩（#20） | 开启 CoupleRitualsFlag 后，篇章内未遮罩的对方回忆下方提供 5 枚暖纸心意小印，本人回忆抬头右侧显示对方暖梅色小印；对方封存回忆以暖纸磨砂轻遮罩隐藏原文与留言，双方写完的盲盒时刻在地点行右侧显示鼠尾草绿「已一起拆开」 | 2026-12-16 | mockups/1.1.0/P-Couple-A/02-stamps-before-after.png | 04-06 | `MomentsPhoneUITests/PhoneMemoryStampsUITests/testStampsTrayApplySwitchRemoveAndChapterReadSurface` |
