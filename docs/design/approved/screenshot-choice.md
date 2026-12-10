# 截图要不要导入：一个勾选项

maple 2026-12-06 01:41 定：截图做成导入时的勾选项，默认不导入；第一次导入时提示一下（有些截图是有意思的聊天记录，该留下）。
01:48 他看了第一版样稿：欢迎页上加勾太丑、不要；选文件夹窗口的勾别放左边，要挪到右边按钮旁；导完的小结、「照片」窗口、选进来的截图照常显示都认可。下面按第二版样稿写。

<!-- approved: macos/Sources/Moments/Import/ScreenshotChoiceViews.swift macos/Sources/Moments/Import/FolderImportStatusRows.swift macos/Sources/Moments/Import/Photos/PhotosImportController.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| screenshot-choice.folder-picker | 选文件夹窗口 | 右下靠着「导入文件夹…」按钮有一个「也导入截图」勾，默认不勾；第一次导入时勾上面多一行小字「聊天记录这类截图默认不导入，想留着就勾上。」，之后不再出现；欢迎页不加东西 | 2026-12-06 | /mnt/project-files/design/screenshot-choice-2026-12-06/样稿-v2.png（第 1 格） | — 巡检不开系统的选文件夹窗口 | `MomentsUITests/MomentsImportUITests/testTickingAlsoImportScreenshotsBringsThemIn` |
| screenshot-choice.photos-window | 从「照片」App 导入窗口 | 数后面淡色「（另有 N 张截图）」；「也导入截图」勾在数字框下面、「以后自动添加新照片」上面；勾上后数变成含截图的数；自动添加新照片也照这个勾 | 2026-12-06 | /mnt/project-files/design/screenshot-choice-2026-12-06/样稿-v2.png（第 2 格） | 14-01（只截得到勾，巡检没有「照片」权限，数不出来） | — 要真实「照片」权限；数和自动添加的规则由 `MomentsTests/ScreenshotImportSkipTests` 管 |
| screenshot-choice.summary | 时刻 · 导完一个有截图的文件夹 | 小结「导入了 N 张 · 跳过了 N 张截图」后面一个「也导入」；点了只补这次跳过的截图，不改记住的勾 | 2026-12-06 | /mnt/project-files/design/screenshot-choice-2026-12-06/样稿-v2.png（第 3 格上） | — 巡检不跑导入 | `MomentsTests/UnreadableFilesImportTests/testTheStatusLineSaysWhatEachFolderLeftOutAndNoneStopsTheOthers` |
| screenshot-choice.screenshots-only | 时刻 · 选了一个只有截图的文件夹 | 淡色 ⓘ「「shots」里只有 7 张截图，没有导入。」，后面「也导入」和 × | 2026-12-06 | /mnt/project-files/design/screenshot-choice-2026-12-06/样稿-v2.png（第 3 格下） | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testAFolderWithNothingToImportSaysWhyAndUnreadableFilesStayOut` |
| screenshot-choice.shown | 时刻、篇章 · 选了导入的截图 | 和普通照片一样按时间排进时刻和那天的篇章，没有截图标记；勾着时本机不再自动藏「像截图的照片」；以前藏着的旧截图不动 | 2026-12-06 | /mnt/project-files/design/screenshot-choice-2026-12-06/样稿-v2.png（第 4 格） | — 巡检不跑导入 | `MomentsUITests/MomentsImportUITests/testTickingAlsoImportScreenshotsBringsThemIn` |
