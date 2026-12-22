# Mac · 四项侧边栏与「最近」页（2026-12-16 页面结构）

maple 2026-12-16 定下 1.1.0 页面结构：Mac 侧边栏固定 4 项（最近 · 篇章 · 时刻 · 足迹），前三项与 iPhone 底部三标签同名同序；「最近删除」有内容时出现，「设置」仍在底部；有照片时默认打开「最近」（空资料库仍直开「时刻」导入引导），未共享单人态隐藏空的对方动态区；「篇章」顶部腾空，取消常驻「那年今日」与足迹小地图条，「足迹」升为独立一级页。

<!-- approved: macos/Sources/Moments/Views.swift macos/Sources/Moments/Recent/MacRecentView.swift macos/Sources/Moments/Recent/MacDailyFeedView.swift macos/Sources/Moments/Recent/MacDailyCirclesSheet.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recent.sidebar | 主窗口 · 四项固定侧边栏 | 侧边栏按「最近 · 篇章 · 时刻 · 足迹」顺序固定 4 项（不做自定义收藏），有删除项才显示「最近删除」，底部保留「设置」；有照片时默认进入「最近」，空资料库仍打开「时刻」导入引导；点「足迹」直达全屏地图且高亮侧边栏、不显示返回按钮 | 2026-12-16 | /mnt/project-files/design/ia-1.1.0/neon/02-mac-four-pages-wireframe.png | 00-01 | `MomentsUITests/MomentsUITests/testSidebarHasRecentChaptersMomentsAndFootprints` |
| mac-recent.page | 最近页 · 首屏骨架 | 暖纸底、大标题「最近」与当天日期；单槽位今天卡（由 `TodayCardPolicy` 控制，展示「那年今日」并支持当天收起）；共享时展示「新动态」，未共享单人态隐藏空的对方动态区；下方「还没写的」篇章卡片排成竖向网格（随宽度 3–4 列，卡片 4:3、文字与操作不变，最多 12 张，整页往下滚即可看全，不再横滑；2026-12-19 maple 经 cola 选方案 B，iPhone 仍横滑），点选直达大图写回忆 | 2026-12-19 | /mnt/project-files/design/ia-1.1.0/opus/02-mac-recent-page-recommended.png；网格：moments-handoff/mockups/1.1.0-recent-unwritten/02-B-vertical-grid.png | 00-01 | `MomentsUITests/MomentsUITests/testSidebarHasRecentChaptersMomentsAndFootprints` |
| mac-recent.daily-feed | 最近页 · 日常流与译文注脚 | 标题「日常」+「手机刚发来的近照 · 只留在日常里，不会自动混进篇章。」+ 右侧圈子筛选胶囊（「我们俩」/各小群/「全部」）与「小群」管理入口；每张日常卡为暖纸卡片，左侧 4:3 冲印白边缩略图配地名与相对时间，右侧头像/发给「圈子」、`TranslatedTextBlock` 译文注脚与留言区、底部「喜欢」+「写一句留言…」+ 本人日常「＋ 收进篇章」按钮（收进后变鼠尾草绿「✓ 已收进「篇章」」） | 2026-12-16 | /mnt/project-files/design/overall-1215/X3-mac-daily-feed.png | 16-01 | `MomentsUITests/MomentsDailyFeedUITests/testDailyFeedFilterTranslateLikeReplyAndQuickPromote` |
| mac-recent.daily-groups | 最近页 · 小群管理弹窗 | 点「小群」弹暖纸 `PaperSheet`，固定置顶「我们俩（与对方共享）」，下方列已创建/已加入小群与成员名单；群主支持移出成员或解散小群，成员支持退出小群（均有二次确认） | 2026-12-16 | /mnt/project-files/design/overall-1215/X3-mac-daily-feed.png | 16-02 | `MomentsUITests/MomentsDailyFeedUITests/testDailyGroupsSheetShowsCirclesAndMembers` |
| mac-recent.more-menu | 最近页 · 右上角「⋯」菜单 | 「最近」标题行右端一个只有图标的「⋯」，菜单里一项「时光胶囊」（信封图标）打开列表；页面上不再有标题旁的「封进时光胶囊…」按钮和常驻胶囊列表，天数一行和到期日的今天卡不变 | 2026-12-21 | moments-handoff/capsule-placement-1221/index.html · 方案 A | 00b-05 | `MomentsUITests/MomentsCoupleRitualsRecentUITests/testDaysCapsuleImportantDatesAndTimeCapsuleFlowsInChinese` |
| mac-recent.capsule-list | 最近页 · 时光胶囊列表弹窗 | 暖纸弹窗「时光胶囊」：可拆、封存中（倒计时，24 小时内可撤回修改，正文不露出）、已拆（可重读）依次排列；底部「封进时光胶囊…」和「完成」；没有信时一行「写一封信，约定未来的某一天一起拆开。」；封存、修改、读信弹窗盖在列表上，关掉回到列表 | 2026-12-21 | moments-handoff/capsule-placement-1221/index.html · 方案 A | 00b-06 | `MomentsUITests/MomentsCoupleRitualsRecentUITests/testTimeCapsuleListFromEmptySealsAndDeletes` |
