# 导入出问题：说对原因，读不了的文件不当成照片

整体审查第 3 条（报告 https://claude.ai/artifact/HYPvwQAnGHQL2f4So4cbo9 ）。
maple 2026-12-05 23:19 定了按推荐做；样稿是报告里这一条的改后图（右边三格）。
12-06 01:17 他点了「都按推荐」：成功的小结用规范的鼠尾草绿（改后图画的是墨色字，见 import-line.done）。
下面按意思写，字照 docs/design/copy.md：改后图的「截屏」叫「截图」、页名加「」；改后图「按设置不导入」那半句里的设置还没有（截图要不要导入的勾选项另有线程在做），现在说 Moments 不导入截图。

<!-- approved: macos/Sources/Moments/Import/FolderImportStatusRows.swift macos/Sources/Moments/Library/LibraryView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| import-errors.screenshots-only | 时刻 · 选了一个只有截图的文件夹 | 顶上一行：淡色 ⓘ、说「shots」里只有 7 张截图、不导入，和 ×；不转圈，不写 0/0，不当成失败；照片数不变 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/03-import-errors.png（第一排右边） | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testAFolderWithNothingToImportSaysWhyAndUnreadableFilesStayOut` |
| import-errors.some-unreadable | 时刻 · 30 张照片和 10 个读不了的文件导完 | 照片数只加 30；一行：勾和「导入了 30 张」，后面⚠「10 个文件读不了，没有导入」、「查看」和 ×；小结几秒后收起，读不了那句留着 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/03-import-errors.png（第二排右边） | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testAFolderWithNothingToImportSaysWhyAndUnreadableFilesStayOut` |
| import-errors.first-import-unreadable | 第一次打开 · 第一次就导入一个只有 5 个坏文件的文件夹 | 一行⚠：「junk」里的 5 个文件都读不了（不是照片，或者已经损坏），没有导入，「查看」和 ×；页面还是空的，中间一句说时刻页还是空的、可以再选一个文件夹；没有篇章、没有占位图 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/03-import-errors.png（第三排右边） | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testAFirstImportOfOnlyUnreadableFilesLeavesThePageEmptyAndSaysWhy` |
