# iPhone · 篇章列表和筛选

maple 2026-12-03 23:14 认可手机样稿 v2，2026-12-04 00:24 全部定稿。
样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「图库」「评论」「修改历史」「一起记录」已经改名）。
2026-12-12 maple 拍板改为系统原生组件：搜索栏、筛选面板的分段控件和子页、长按卡片的菜单都用系统的（`.native-` 开头的几行）。面板底色不在其中，仍是玻璃上铺纸色。

<!-- approved: macos/Sources/MomentsPhone/Chapters/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-chapters.list | 阶段 1 · 篇章列表 | 大标题「篇章」+ 旁边小字「N 个篇章」；每个篇章一张卡：左边三张照片叠放（白边相纸、错开旋转），右边日期（纪念日、日常这类前面带类型，赤陶色）、篇章名、城市（多城「京都 → 大阪」）、「N 张照片」、两个头像各跟一个数字 +「条回忆」；共享的右上角一枚玻璃小标「共享中」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A3-chapters.png | 03-01 | `MomentsPhoneUITests/ChaptersUITests/testChaptersListShowsCardsAndOpensChapter` |
| iphone-chapters.dark | 阶段 1 · 深色 | 叠放的白边相纸像放在深色桌面上 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N2-dark-chapters.png | 03-01 | — 外观由发版巡检深色图人看 |
| iphone-chapters.filter | 阶段 1 · 筛选面板 | 点右上「筛选」从下面升起一块玻璃面板，后面的页面隐约可见；左上 ×、中间「筛选」、右上赤陶色 ✓；「回忆」一行三段：全部 / 还没写的 / 写过的；「其他」：只看收藏（开关）、日期（全部 ›）、地点（全部 ›）；底部一个大按钮「显示 N 张照片」；用了筛选后按钮变「筛选（2）」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A6-filter.png | 03-03 | `MomentsPhoneUITests/ChaptersUITests/testFilterSheetFiltersChaptersAndUpdatesBadge` |
| iphone-chapters.filter-people | 阶段 2 · 筛选按人 | 筛选面板里「人物」一行头像，可多选，选中的带 ✓，最后是「更多」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A6-filter.png | — 阶段 2 | — 阶段 2 |
| iphone-chapters.filter-dark | 阶段 1 · 筛选深色 | 深色玻璃面板，后面的篇章隐约可见 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N7-dark-filter.png | 03-03 | — 外观由发版巡检深色图人看 |
| iphone-chapters.native-search | 2026-12-12 · 搜索 | 系统搜索栏一直显示在导航栏里：头像和「筛选」下面、大标题「篇章」上面；点进去是系统的键盘和取消；页面里没有纸色胶囊搜索框 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d2_chapters_after_light.png | 03-01 | `MomentsPhoneUITests/ChaptersUITests/testSystemSearchFieldFiltersChapters` |
| iphone-chapters.native-filter | 2026-12-12 · 筛选面板 | 标题栏是系统的：左上系统关闭键、中间「筛选」、有筛选时右上「重置」；「回忆」和「类型」两行是系统分段控件；底部大按钮「显示 N 张照片」；面板底仍是玻璃上铺纸色 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d3_filter_main_after_light.png | 03-03 | `MomentsPhoneUITests/ChaptersUITests/testFilterSheetFiltersChaptersAndUpdatesBadge` |
| iphone-chapters.native-filter-subpage | 2026-12-12 · 筛选子页 | 点日期、地点（人多时点「更多」）在面板里推入子页：系统行内标题（「日期」「地点」「人物」）、左上系统返回键，能从左边缘滑回；子页没有「显示 N 张照片」，选一项自动回到筛选主页 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d3_filter_subpage_after_light.png | 03-05 | `MomentsPhoneUITests/ChaptersUITests/testFilterSubpagesPushInsideTheSheetAndSwipeBack` |
| iphone-chapters.native-card-menu | 2026-12-12 · 长按篇章卡片 | 系统菜单：「重命名」，有手动封面时还有「用自动封面」；菜单上方浮起这个篇章：封面大图，下面日期、篇章名、城市、「N 张照片」 | 2026-12-12 | Item 126 原生组件对比页（改前改后截图，协调线程 2026-12-12 交给 maple）：d6_chapter_card_after_light.png | 03-04 | `MomentsPhoneUITests/ChaptersUITests/testLongPressOnChapterCardShowsPreviewAndMenu` |
| iphone-chapters.footprints-bar | 2026-12-16 · 篇章顶 42 pt 足迹条 | 搜索栏下方一行 42 pt 暖纸足迹条「足迹 · N 国 · N 城 · 一起 N 国   展开 ↗」（不放「想去」计数，无共享/无一起去过国家时省去「一起 N 国」），保留 3 个底部标签不加栏 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Map/01-chapters-map-entry-before-after.png | 03-01 | `MomentsPhoneUITests/ChaptersUITests/testFootprintsBarOpensWorldMapAndSwitchesAllAndTogetherInChinese` |
| iphone-chapters.footprints-map | 2026-12-16 · 全屏足迹世界地图（浅色与深色） | 点足迹条展开全屏世界地图：顶部左上返回、中间原生分段切换「全部足迹 \| 一起去过」（无恋人且无共享时隐藏）、右上「全部」复原视角；地图聚簇标点与赤陶航迹；底部玻璃卡片显示国家/城市计数、去过的国家清单、选中城市篇章入口与「一起去过」双人摘要；自适应浅色与深色外观 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Map/02-iphone-world-map-all-vs-together.png · 05-iphone-map-dark.png | 03-06 | `MomentsPhoneUITests/ChaptersUITests/testFootprintsBarOpensWorldMapAndSwitchesAllAndTogetherInChinese` |
