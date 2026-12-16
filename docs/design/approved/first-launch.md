# 第一次导入：页面上看得到在导入

整体审查第 1 条（报告 https://claude.ai/artifact/HYPvwQAnGHQL2f4So4cbo9 ）。maple 2026-12-05 23:19 定了按推荐做，并说报告里这一条的改后图就是他定的样子；做进第 1 条的 PR。改后图说明里的「读完第一批就切到时刻页、后面边导边出现」要改照片放进库的时机，按交接单归卡顿线程以后评估，这份清单不含这一句；页面那句里的「一批」也跟着它走，现在写「读完就会出现在这里」。

<!-- approved: macos/Sources/Moments/Library/LibraryView.swift macos/Sources/Moments/Import/FolderImportStatusRows.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| first-launch.importing | 第一次打开 · 导入中 | 纸飞机和「把照片带进 Moments」下面那句换成说正在读取照片的日期和地点、读完就会出现在这里；原来按钮的位置是进度条、已读张数/总张数和「取消」；两个导入按钮在它下面并排、变灰 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/01-first-import.png | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testTheFirstImportShowsItsProgressAndRestsTheButtons` |
| first-launch.empty | 第一次打开 · 空资料库 | 主按钮是实心赤陶「从「照片」App 导入…」，下面次按钮「导入文件夹…」，底部安静一行说明：收到对方共享链接可直接打开加入、同一 Apple 账号的资料库会自动同步 | 2026-12-15 | /mnt/project-files/design/overall-1215/12-first-launch-mac.png | 12-01 | `MomentsUITests/MomentsImportUITests/testFirstLaunchPrioritizesApplePhotosAndShowsJoinGuidance` |
