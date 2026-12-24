# 搜索框、回忆册称呼、备份出错（整体审查第 20 条）

maple 2026-12-05 整体审查第 20 条「按推荐」：文字不再指向已经不存在的设置；搜索框提示在小窗口下不再被截断；「自动备份」出错时整句显示。
样稿是审查报告第 20 条的改后图（回忆册「称呼」那一处、最小窗口的搜索框）；备份那一行图上没有，照图下面的话写。

<!-- approved: macos/Sources/Moments/Library/LibraryFilterBar.swift macos/Sources/Moments/Export/MemoryBookSheet.swift macos/Sources/Moments/Backup/BackupViews.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| text-fixes.search | 时刻页 · 工具栏的搜索框（最小窗口） | 框里只写「搜索」（和系统一样），不再是一长串被截断的「搜索人物、地点、」；点进去以后下面一行小字说能搜什么：「搜索人物、地点、篇章、年份、回忆和留言」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/20-stale-text.png | 01-01 | `MomentsUITests/MomentsUITests/testSearchSaysSearchAndTheBookSaysWhereItsNamesGo` |
| text-fixes.book-names | 做成回忆册 · 称呼 | 「称呼」一行是两个人的名字和「修改…」；点「修改…」后，名字框下面小字「册子里每条回忆都会写明是谁写的。名字改一次，「把回忆存成文字」也用这一组。」，不再说「和设置里的是同一组」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/20-stale-text.png | 04-09 | `MomentsUITests/MomentsUITests/testSearchSaysSearchAndTheBookSaysWhereItsNamesGo` |
| text-fixes.backup-failed | 设置 · 自动备份没成功时 | 「没能备份：原因」整句显示，长了就换行，不从中间截断；旁边「从备份恢复…」照样在 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/20-stale-text.png （图下面那段话，图上没有这一状态） | — 巡检的资料库没有备份出错 | `MomentsUITests/MomentsUITests/testAFailedBackupSaysWhyInFull` |
