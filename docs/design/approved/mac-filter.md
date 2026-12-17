# Mac · 筛选浮层人物内联头像多选与日期快选（产品 #40）

maple 2026-12-16 拍板 P-FilterCal 第 1、2 题全部按推荐：Mac 筛选浮层将人物改为内联头像多选（优先「我 / 恋人」与常拍的人，前 6–8 位直接展示，超出收纳进「更多 ›」浮层），日期行平铺「近 30 天 / 今年 / 去年」一键快选与「自定义…」按钮，点「自定义…」展开原五模式日历。

<!-- approved: macos/Sources/Moments/Library/LibraryFilterBar.swift macos/Sources/Moments/Library/LibraryFilterPeopleViews.swift macos/Sources/Moments/Library/DateFilterPicker.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-filter.inline-people-and-presets | 时刻 · 筛选浮层主面板 | 人物一节以圆形头像胶囊内联多选（点完不合上，超出前 6–8 位收纳进「更多 ›」浮层）；日期一节平铺「近 30 天 / 今年 / 去年 / 自定义…」胶囊；下方保留「其他条件」与已选筛选胶囊及「清除筛选」 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/01-mac-filter-before-after.png | 01-05 | `MomentsUITests/MomentsLibraryFilterUITests/testInlinePeopleMultiSelectAndMorePopover` |
| mac-filter.custom-date | 时刻 · 筛选浮层展开自定义日期 | 点「自定义…」在旁展开原五模式日历（按天 / 之后 / 之前 / 按月 / 按年），顶部显示「自定义日期范围」与当前日期摘要，保留有照圆点与「清除」 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-FilterCal/02-mac-filter-custom-date.png | 01-06 | `MomentsUITests/MomentsLibraryFilterUITests/testDateQuickPicksAndCustomRangePopover` |
