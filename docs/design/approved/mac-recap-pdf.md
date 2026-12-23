# Mac · 存成年度回忆册 PDF 预览弹窗（P-Recap R3）

maple 2026-12-16 晚拍板（`QUESTIONS.md`）：从「篇章 › 回顾」顶栏主按钮「存成年度回忆册 PDF…」按 2026-12-19 定下的方案 A 先挑照片，再进入原生 `PaperSheet` 预览弹窗，左侧翻看整本，点一页可以改（maple 2026-12-22 同意合入，取代之前只有封面和一页样张的预览），右侧提供年份、包含对方回忆与留言、附年度足迹统计页、纸张大小与本机无 EXIF/精确经纬度说明，底栏显示预计文件大小与「取消」「存成 PDF…」主按钮；排版与写入复用既有 `MemoryBookPDF` Core Graphics 管线，后台渲染带进度与取消。

自动挑选（maple 2026-12-22 同意合入，早上看过后可能再调）：每月张数不变，同一天先最多 2 张、同一篇章先最多 3 张，这个月没有别的照片了再从超出的里按原顺序补满；手动增减的照片和封面不受影响。

内页排版（同上）：每个月或专题打开就是一个跨页，两人都写过或都收藏的照片放大，照片整张印出，文字排在自己的照片旁边或下面；全部规则在 `docs/design/album-layout.md`，取代之前的内页版式。

<!-- approved: macos/Sources/Moments/Export/YearRecapPDFSheet.swift macos/Sources/Moments/Export/AnnualAlbumPicker.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-recap-pdf.sheet | 篇章 › 回顾 · 存成年度回忆册 PDF 弹窗 | 标题「存成年度回忆册 PDF」，副行「一共 N 页，点一页可以改」，改过的加「改过 N 页」；左侧暖纸底上一次看两页（封面单独一页），两边箭头和左右方向键翻页，下面写月份和页码，再下面一条缩略图（封面、足迹、各个月），看着的那一格有强调色框；右侧暖纸卡片是年份、包含对方回忆与留言、附年度足迹统计页、纸张大小（默认 A5），下面是本机无 EXIF/精确经纬度说明；底栏左侧「挑照片」和预计文件大小，右「取消」与强调色「存成 PDF…」 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/03-存之前翻整本.png | 04-14 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testWholeBookCanBeLookedThrough` |
| mac-recap-pdf.small | 存成年度回忆册 PDF · 小窗口 | 弹窗 870×520，左边整本、缩略图和右边设置都在，底栏按钮不被挡住（大窗口最大 1040×690） | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/07-小窗口.png | — 巡检只用一种窗口大小 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testWholeBookInSmallWindow` |
| mac-recap-pdf.page | 存成年度回忆册 PDF · 点一页来改 | 选中的页有强调色框；右栏换成这一页：「换个版式」最多 4 个小图，「点一张来换」列出这页照片，「这页不要字」开关，「恢复自动排的」没改过时是灰的，「完成」回到设置 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/04-改一页.png | 04-15 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testWholeBookCanBeLookedThrough` |
| mac-recap-pdf.swap | 存成年度回忆册 PDF · 换照片 | 不另弹窗口：右栏列出这个月没放进来的照片，写明只换这一张、别的页不动，「返回」回到这一页 | 2026-12-22 | /mnt/project-files/design/album-layout-2026-12-22/05-换照片.png | — 合成资料库里这一页不一定有可换的照片 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testWholeBookCanBeLookedThrough` |
| mac-recap-pdf.picker | 篇章 › 回顾 · 挑照片 | 「挑选回忆册里的照片」按月显示缩略图和已选数量，自动挑选的照片已勾选，可增减照片、换封面、恢复自动挑选；「收录内容」移到这一步，每月最多默认 5 张，底栏可取消或进入「下一步：预览排版」 | 2026-12-19 | mockups/1.1.0-annual-album/02-A-pick-then-auto-layout.png | 04-13 | `MomentsUITests/MomentsChaptersRecapPDFUITests/testAnnualAlbumPickerInSmallWindow` |
