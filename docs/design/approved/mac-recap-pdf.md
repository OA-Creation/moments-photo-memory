# Mac · 存成年度回忆册 PDF 预览弹窗（P-Recap R3）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：从「篇章 › 回顾」顶栏主按钮「存成年度回忆册 PDF…」按 2026-12-19 定下的方案 A 先挑照片，再进入原生 `PaperSheet` 预览弹窗，左侧实时显示暖纸白边跨页预览（封面与示例月度页），右侧提供年份、包含对方回忆与留言、附年度足迹统计页、纸张大小与本机无 EXIF/精确经纬度说明，底栏显示预计文件大小与「取消」「存成 PDF…」主按钮；排版与写入复用既有 `MemoryBookPDF` Core Graphics 管线，后台渲染带进度与取消。

自动挑选（maple 2026-12-22 同意合入，早上看过后可能再调）：每月张数不变，同一天先最多 2 张、同一篇章先最多 3 张，这个月没有别的照片了再从超出的里按原顺序补满；手动增减的照片和封面不受影响。

内页排版（同上）：每个月或专题打开就是一个跨页，两人都写过或都收藏的照片放大，照片整张印出，文字排在自己的照片旁边或下面；全部规则在 `docs/design/album-layout.md`，取代之前的内页版式。

<!-- approved: macos/Sources/Moments/Export/YearRecapPDFSheet.swift macos/Sources/Moments/Export/AnnualAlbumPicker.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recap-pdf.sheet | 篇章 › 回顾 · 存成年度回忆册 PDF 弹窗 | 原生 `PaperSheet` 标题「存成年度回忆册 PDF」与实时页数副行；左侧暖纸凹槽内左右两张 `Paper.printPaper` 印刷跨页预览（封面 + 示例内页含作者配色回忆与页码）；右侧暖纸卡片含年份、包含对方回忆与留言开关、附年度足迹统计页开关、纸张大小（默认 A5）与下方本机无 EXIF/精确经纬度说明；底栏左侧显示预计文件大小，可返回「挑照片」，右「取消」与强调色「存成 PDF…」按钮 | 2026-12-19 | mockups/1.1.0/P-Recap/04-mac-recap-pdf-sheet.png | — 弹窗状态由独立 UI 测试验证 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testYearRecapOpensPDFSheetAndCancelsInChinese` |
| mac-recap-pdf.picker | 篇章 › 回顾 · 挑照片 | 「挑选回忆册里的照片」按月显示缩略图和已选数量，自动挑选的照片已勾选，可增减照片、换封面、恢复自动挑选；「收录内容」移到这一步，每月最多默认 5 张，底栏可取消或进入「下一步：预览排版」 | 2026-12-19 | mockups/1.1.0-annual-album/02-A-pick-then-auto-layout.png | 04-13 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testAnnualAlbumPickerInSmallWindow` |
