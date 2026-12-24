# Mac · 篇章做成回忆册

maple 2026-12-22 同意合入，早上看过后可能再调：从篇章的「更多 › 做成回忆册…」打开就看到整本，和年度回忆册用同一套排版（`docs/design/album-layout.md`）、同一个翻页区和改页的右栏。「称呼」那一行见 `text-fixes.md`。

<!-- approved: macos/Sources/Moments/Export/MemoryBookSheet.swift macos/Sources/Moments/Export/ChapterBookPlan.swift macos/Sources/Moments/Export/AlbumBookView.swift macos/Sources/Moments/Export/AlbumPageEditor.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-chapter-book.sheet | 做成回忆册 · PDF | 标题「做成回忆册」，副行「一共 N 页，点一页可以改」；左侧翻整本，下面写第几天和页码，再下面一条缩略图；右侧三张暖纸卡片：格式、照片、纸张大小（默认 A5）；篇章和当天的回忆、地点介绍、回忆下的留言；称呼和「修改…」；最下面是本机生成、无 EXIF/精确经纬度的说明；底栏左侧预计文件大小，右「取消」和强调色「存成 PDF…」 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/10-篇章回忆册-预览.png | 04-09 | `MomentsUITests/MomentsUITests/testChapterShowsItsWholeMemoryBook` |
| mac-chapter-book.page | 做成回忆册 · 点一页来改 | 和年度回忆册一样：右栏换成这一页的版式、照片、「这页不要字」、「恢复自动排的」，「完成」回到设置 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/04-改一页.png | — 和 04-15 同一个右栏 | `MomentsUITests/MomentsUITests/testChapterShowsItsWholeMemoryBook` |
| mac-chapter-book.markdown | 做成回忆册 · 文字和图片 | 「格式」选「文字和图片」：左侧只写原来那句说明，不显示页面，右侧没有「纸张大小」，按钮是「保存…」 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/README.md | — 巡检只截 PDF | `MomentsUITests/MomentsUITests/testChapterExportsAMemoryBookFromItsMoreMenuInTheSmallWindow` |
