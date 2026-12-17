# Mac · 时刻页按月历翻旧照与四季时光年览（产品 #41）

maple 2026-12-16 拍板 P-FilterCal 第 3、4 题全部按推荐：Mac「时刻」工具栏提供原生「网格 | 月历」双段切换（按窗口记忆，不新增侧边栏项）；月历展示 7 列照片格、左下双人圆点与右侧「当日快览」抽屉，并可进入「四季时光」12 月柔和色块年览（综合照片张数与写过回忆着色，零打卡天数、零数字）。

<!-- approved: macos/Sources/Moments/Library/CalendarBrowseView.swift macos/Sources/Moments/Library/CalendarBrowseModel.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-calendar.month | 时刻 · 按月历翻旧照 | 工具栏原生「网格 \| 月历」双段切换；月历 7 列有照日格显示封面缩略图、右上日期、右下张数与左下双人/作者圆点；底部图例与轻提示；右侧「当日快览」抽屉展示当日 2×2 缩略图、回忆卡片与强调色「翻看这一天的 N 张照片」按钮 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/03-mac-calendar-month.png | — 新增视图切换，发版巡检待后续补充 | `MomentsUITests/MomentsLibraryCalendarUITests/testMomentsSegmentedSwitchMonthGridDayDrawerYearOverviewAndFilters` |
| mac-calendar.year | 时刻 · 四季时光年览 | 标题「YYYY 四季时光」与全年照片/回忆计数、年份切换与「回到某月」按钮；12 个月卡片内仅展示 7 列暖纸柔和色块（无连续天数、无格内数字），底部「浅 ··· 深」色阶图例；点任意月直达该月月历 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/04-mac-calendar-year.png | — 新增视图切换，发版巡检待后续补充 | `MomentsUITests/MomentsLibraryCalendarUITests/testMomentsSegmentedSwitchMonthGridDayDrawerYearOverviewAndFilters` |
