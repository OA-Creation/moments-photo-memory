# 大图取不到原图时说原因（整体审查第 13 条）

maple 2026-12-05 整体审查第 13 条「按推荐」：清晰图取不到时，在图上说原因，配「再试一次」，视频同理。
样稿是审查报告的改后图（13 那一行右边）；句子照报告的推荐写，「照片」App 的写法照 `docs/design/copy.md`。
「原图被删或挪走」那一句早已定稿，在 `joining-and-original.md`，不在这里。
maple 2026-12-07 又定：原图没取到、又说不清原因时（文件在却打不开、视频文件放不出来，或联网时「照片」没给原图），也在同一个位置说一句「原图没能打开」，配「再试一次」。
这一句没有另画样稿，位置和样式照第 13 条的改后图。

<!-- approved: macos/Sources/Moments/Library/PhotoViewer.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| viewer-original.needs-network | 大图 · 原图在 iCloud、这台 Mac 没联网 | 图上「磁盘未连接」那个位置、同一个样式，一行「要联网才能从 iCloud 取原图」，后面「再试一次」；视频也一样 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/13-viewer-map-days.png | — 巡检的演示照片既不在文件夹里也不在「照片」App 里，出不了这一行；界面测试用测试开关造出来并截图 | `MomentsUITests/MomentsUITests/testViewerSaysWhyTheOriginalDidNotComeAndTriesAgain` |
| viewer-original.no-photos-access | 大图 · 没给「照片」App 权限 | 同一个位置、同一个样式，一行「没有「照片」App 的权限」，后面「再试一次」；视频也一样 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/13-viewer-map-days.png | — 同上 | `MomentsUITests/MomentsUITests/testViewerSaysWhyTheOriginalDidNotComeAndTriesAgain` |
| viewer-original.could-not-open | 大图 · 原图没取到，又说不清原因（文件在却打不开、视频文件放不出来，或联网时「照片」没给原图） | 同一个位置、同一个样式，一行「原图没能打开」，后面「再试一次」；视频也一样 | 2026-12-07 | /mnt/project-files/review-2026-12-05/images/13-viewer-map-days.png | — 同上 | `MomentsUITests/MomentsUITests/testViewerSaysWhyTheOriginalDidNotComeAndTriesAgain`、`MomentsUITests/MomentsUITests/testAVideoThatWontPlaySaysItCouldNotOpen` |
