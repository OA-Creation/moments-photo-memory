# iPhone · 明信片与故事卡（P-iOS-Export #23 PR A）

P-iOS-Export 样稿（2026-12-18，浅色/深色中文版：`mockups/1.1.0/P-iOS-Export/index.html`）：将 Mac 的明信片与篇章故事卡带到 iPhone，采用 `PhoneNavigationSheet` 半屏原生弹窗与暖纸实时预览，分享直达系统分享面板，零新增权限、零网络上传，输出不含 EXIF 与精确经纬度，分享后自动删除临时文件。

<!-- approved: macos/Sources/MomentsPhone/Export/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-export.postcard | 照片全屏 · 做成明信片弹窗 | 照片全屏顶栏右上「⋯」菜单拉起半屏原生弹窗；上方正/背面切换与暖纸明信片实时预览（支持拖动裁切）；下方成组选项（样式、正面日期/地点开关、背面留言）与底部固定无 EXIF 说明及赤陶强调色「分享明信片…」主按钮 | 2026-12-18 | mockups/1.1.0/P-iOS-Export/index.html | 10-01 | `MomentsPhoneUITests/ExportUITests/testPostcardEntryFromFullScreenPhotoOpensSheetAndTogglesOptions` |
| iphone-export.story-card | 篇章阅读 · 做成故事卡弹窗 | 篇章阅读页右上「⋯」菜单拉起半屏原生弹窗；上方 9:16 竖图 / 4:5 冲印卡切换与暖纸故事卡实时预览；下方「附精选回忆」与「包含对方的回忆」开关（默认开启）、底部固定隐私说明与「分享故事卡…」主按钮 | 2026-12-18 | mockups/1.1.0/P-iOS-Export/index.html | 10-02 | `MomentsPhoneUITests/ExportUITests/testChapterStoryCardEntryOpensSheetAndTogglesOptions` |
