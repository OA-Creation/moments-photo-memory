# iPhone · 时刻页按月历翻旧照与四季时光年览（产品 #41）

maple 2026-12-16 拍板 P-FilterCal 第 3、4 题全部按推荐：iPhone「时刻」顶栏提供原生「网格 | 月历」双段切换（保持 3 标签底栏）；月历支持浅色暖纸与深色夜里的纸双外观，展示 7 列照片格、左下作者圆点与底部当日快览卡，并可进入「四季时光」12 月柔和色块年览（综合照片张数与写过回忆着色，零连续天数、零格内数字）。

<!-- approved: macos/Sources/MomentsPhone/Moments/MomentsCalendarView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-moments-calendar.switch | 时刻 · 网格与月历切换 | 保持底部 3 标签栏不变；顶部提供原生「网格 \| 月历」双段切换，切到月历时隐藏多选「选择」按钮，保留筛选与搜索联动 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/05-iphone-moments-before-after.png | 09-01 | `MomentsPhoneUITests/MomentsCalendarUITests/testMomentsGridCalendarSwitchDayCardAndYearOverview` |
| iphone-moments-calendar.month | 时刻 · 按月历翻旧照（浅/深） | 7 列有照日格显示封面缩略图、右上日期与左下作者圆点；上方月份切换与「四季时光」入口；下方作者图例与暖纸/暖夜当日快览卡（可点开当天照片与回忆） | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/06-iphone-calendar-light.png | 09-06 | `MomentsPhoneUITests/MomentsCalendarUITests/testMomentsGridCalendarSwitchDayCardAndYearOverview` |
| iphone-moments-calendar.year | 时刻 · 四季时光年览（浅/深） | 顶部返回当前月按钮与年份菜单；标题「四季时光」与全年照片/回忆计数；12 个月卡片展示 7 列柔和暖纸/暖夜色块（无连续天数、无格内数字），底部温和说明卡与色阶图例；轻点任意月直达该月月历 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/07-iphone-calendar-dark.png | 09-07 | `MomentsPhoneUITests/MomentsCalendarUITests/testMomentsGridCalendarSwitchDayCardAndYearOverview` |
