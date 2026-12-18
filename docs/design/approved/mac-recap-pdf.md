# Mac · 存成年度回忆册 PDF 预览弹窗（P-Recap R3）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：从「篇章 › 回顾」顶栏主按钮「存成年度回忆册 PDF…」拉起原生 `PaperSheet` 预览弹窗，左侧实时显示暖纸白边跨页预览（封面与示例月度页），右侧提供年份、收录内容、包含对方回忆与留言、附年度足迹统计页、纸张大小与本机无 EXIF/精确经纬度说明，底栏显示预计文件大小与「取消」「存成 PDF…」主按钮；排版与写入复用既有 `MemoryBookPDF` Core Graphics 管线，后台渲染带进度与取消。

<!-- approved: macos/Sources/Moments/Export/YearRecapPDFSheet.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recap-pdf.sheet | 篇章 › 回顾 · 存成年度回忆册 PDF 弹窗 | 原生 `PaperSheet` 标题「存成年度回忆册 PDF」与实时页数副行；左侧暖纸凹槽内左右两张 `Paper.printPaper` 印刷跨页预览（封面 + 示例内页含作者配色回忆与页码）；右侧暖纸卡片含年份、收录内容、包含对方回忆与留言开关、附年度足迹统计页开关、纸张大小（默认 A5）与下方本机无 EXIF/精确经纬度说明；底栏左预计文件大小、右「取消」与强调色「存成 PDF…」按钮 | 2026-12-16 | mockups/1.1.0/P-Recap/04-mac-recap-pdf-sheet.png | — 弹窗状态由独立 UI 测试验证 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testYearRecapOpensPDFSheetAndCancelsInChinese` |
